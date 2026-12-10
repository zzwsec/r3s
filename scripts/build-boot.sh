#!/usr/bin/env bash
# 编译主线 U-Boot 与 Linux 内核/DTB，产出 u-boot-rockchip.bin、kernel-stage 目录及独立内核包
#
# 必需环境变量: BASE_DIR BUILD_DIR DIST_DIR LINUX_VERSION
# 可选环境变量: LINUX_SOURCE_VERSION（上游源码版本，默认与 LINUX_VERSION 相同）
#
# 上游参考：
#   U-Boot:          https://github.com/u-boot/u-boot
#   R3S defconfig:   https://github.com/u-boot/u-boot/blob/v2026.10/configs/nanopi-r3s-rk3566_defconfig
#   U-Boot Rockchip: https://docs.u-boot.org/en/latest/board/rockchip/rockchip.html
#   Rockchip rkbin:  https://github.com/rockchip-linux/rkbin
#   Linux kernel:    https://cdn.kernel.org/pub/linux/kernel/
set -euo pipefail

: "${BASE_DIR:?BASE_DIR 未设置}" \
  "${BUILD_DIR:?BUILD_DIR 未设置}" \
  "${DIST_DIR:?DIST_DIR 未设置}" \
  "${LINUX_VERSION:?LINUX_VERSION 未设置}"

# U-Boot 属于与硬件强绑定的引导固件，固定到已验证版本，不跟随上游追新
readonly UBOOT_VERSION="v2026.10"
readonly UBOOT_REPO="https://github.com/u-boot/u-boot.git"
readonly UBOOT_DEFCONFIG="nanopi-r3s-rk3566_defconfig"
readonly RKBIN_REPO="https://github.com/rockchip-linux/rkbin.git"
readonly LINUX_MIRROR="https://cdn.kernel.org/pub/linux/kernel"
readonly LINUX_SOURCE_VERSION="${LINUX_SOURCE_VERSION:-$LINUX_VERSION}"
readonly LOCAL_VER="-r3s"
readonly DTB="rockchip/rk3566-nanopi-r3s.dtb"

readonly SRC_DIR="$BUILD_DIR/src"
readonly WORK_DIR="$BUILD_DIR/work"
readonly ARTIFACT_DIR="$BUILD_DIR/artifacts"
readonly STAGE_DIR="$ARTIFACT_DIR/kernel-stage"
readonly FRAGMENT="$BASE_DIR/kernel/r3s-router.fragment"
readonly KERNEL_SRC="$SRC_DIR/linux-${LINUX_SOURCE_VERSION}"
readonly KERNEL_OUT="$WORK_DIR/linux-${LINUX_VERSION}"
readonly KERNEL_ARCHIVE="nanopi-r3s-linux-${LINUX_VERSION}.tar.xz"
JOBS="$(nproc)"
readonly JOBS

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [$1] ${*:2}"; }

curl_safe() {
    curl -sS --retry 3 --retry-connrefused --connect-timeout 10 --speed-limit 1024 --speed-time 30 "$@"
}

# 用法: latest_file <dir> <glob>
# 按版本号排序输出最新的匹配文件；无匹配时返回非 0
latest_file() {
    local -a files
    shopt -s nullglob
    # shellcheck disable=SC2206  # $2 是有意不加引号的 glob 模式
    files=("$1"/$2)
    shopt -u nullglob
    (( ${#files[@]} )) || return 1
    printf '%s\n' "${files[@]}" | sort -V | tail -n 1
}

kmake() { make -C "$KERNEL_SRC" O="$KERNEL_OUT" ARCH=arm64 "$@"; }

# 1. 编译 U-Boot（DDR TPL 与 BL31 取自 rkbin 最新版本）
build_uboot() {
    local rkbin_src="$SRC_DIR/rkbin"
    local uboot_src="$SRC_DIR/u-boot-${UBOOT_VERSION}"
    local uboot_out="$WORK_DIR/u-boot-${UBOOT_VERSION}"
    local uboot_commit tpl bl31

    log U-Boot "拉取 Rockchip rkbin (DDR TPL / BL31)"
    git clone --depth 1 "$RKBIN_REPO" "$rkbin_src"
    log U-Boot "拉取主线 U-Boot ${UBOOT_VERSION}"
    git init --quiet "$uboot_src"
    git -C "$uboot_src" remote add origin "$UBOOT_REPO"
    git -C "$uboot_src" fetch --depth 1 origin tag "$UBOOT_VERSION"
    uboot_commit="$(git -C "$uboot_src" rev-parse --verify "refs/tags/${UBOOT_VERSION}^{commit}")"
    git -C "$uboot_src" checkout --quiet --detach "$uboot_commit"
    log U-Boot "已检出提交 $uboot_commit"

    tpl="$(latest_file "$rkbin_src/bin/rk35" 'rk3566_ddr_1056MHz_v*.bin')" \
        || die "未找到 RK3566 DDR TPL 文件"
    bl31="$(latest_file "$rkbin_src/bin/rk35" 'rk3568_bl31_v*.elf')" \
        || die "未找到 RK3568/RK3566 BL31 文件"
    log U-Boot "使用 TPL=${tpl##*/}, BL31=${bl31##*/}"

    log U-Boot "编译 ${UBOOT_DEFCONFIG}"
    mkdir -p "$uboot_out"
    make -C "$uboot_src" O="$uboot_out" ARCH=arm "$UBOOT_DEFCONFIG"
    make -C "$uboot_src" O="$uboot_out" ARCH=arm BL31="$bl31" ROCKCHIP_TPL="$tpl" -j"$JOBS"

    [[ -s "$uboot_out/u-boot-rockchip.bin" ]] || die "未生成 u-boot-rockchip.bin"
    cp "$uboot_out/u-boot-rockchip.bin" "$ARTIFACT_DIR/"
    log U-Boot "编译完成: $ARTIFACT_DIR/u-boot-rockchip.bin"
}

# 2. 下载并解压内核源码
fetch_kernel() {
    local archive="linux-${LINUX_SOURCE_VERSION}.tar.xz"
    log Kernel "下载并解压 Linux ${LINUX_SOURCE_VERSION}"
    curl_safe -fL "${LINUX_MIRROR}/v${LINUX_SOURCE_VERSION%%.*}.x/${archive}" -o "$SRC_DIR/$archive"
    xz -T0 -dc "$SRC_DIR/$archive" | tar -xf - -C "$SRC_DIR"
    rm -- "$SRC_DIR/$archive"
}

# 校验 fragment 中所有 =y 选项是否在最终 .config 中生效；未生效项输出到 stderr
verify_kconfig() {
    local line actual failed=0
    while IFS= read -r line; do
        [[ "$line" =~ ^CONFIG_[A-Z0-9_]+=y$ ]] || continue
        grep -Fqx "$line" "$KERNEL_OUT/.config" && continue
        actual="$(grep "^${line%%=*}=" "$KERNEL_OUT/.config" || echo "MISSING/NOT_SET")"
        echo "[ERROR] Kconfig 未生效: 期望 ${line}，实际 ${actual}" >&2
        failed=1
    done < "$FRAGMENT"
    return "$failed"
}

# 3. 生成 defconfig 并合并路由器配置片段
configure_kernel() {
    [[ -f "$FRAGMENT" ]] || die "缺少内核配置片段: $FRAGMENT"
    log Kernel "生成 defconfig 并合并内核配置片段"
    mkdir -p "$KERNEL_OUT"
    kmake defconfig
    (
        cd "$KERNEL_OUT"
        ARCH=arm64 "$KERNEL_SRC/scripts/kconfig/merge_config.sh" \
            -m -O "$KERNEL_OUT" "$KERNEL_OUT/.config" "$FRAGMENT"
    )
    kmake olddefconfig

    verify_kconfig || die "内核配置片段校验失败"
    log Kernel "Kconfig 片段全部 =y 符号校验通过"
}

# 4. 编译 Image、模块与 DTB，并安装到 kernel-stage
build_kernel() {
    log Kernel "编译 Image、模块与 ${DTB##*/} (LOCALVERSION=${LOCAL_VER})"
    kmake LOCALVERSION="$LOCAL_VER" KCFLAGS="-pipe" -j"$JOBS" Image modules "$DTB"

    rm -rf "$STAGE_DIR"
    mkdir -p "$STAGE_DIR/boot/dtbs/rockchip"
    cp "$KERNEL_OUT/arch/arm64/boot/Image" "$STAGE_DIR/boot/Image"
    cp "$KERNEL_OUT/arch/arm64/boot/dts/$DTB" "$STAGE_DIR/boot/dtbs/rockchip/"

    kmake LOCALVERSION="$LOCAL_VER" INSTALL_MOD_PATH="$STAGE_DIR" INSTALL_MOD_STRIP=1 \
        modules_install
    # 去掉指向构建目录的 build/source 符号链接
    find "$STAGE_DIR/lib/modules" -maxdepth 2 \( -name build -o -name source \) -delete 2>/dev/null || true
}

# 5. 打包独立内核包并生成校验文件
pack_kernel() {
    log Kernel "打包 ${KERNEL_ARCHIVE}"
    tar -C "$STAGE_DIR" -cf - boot lib/modules | xz -T0 -c > "$DIST_DIR/$KERNEL_ARCHIVE"
    (
        cd "$DIST_DIR"
        sha256sum "$KERNEL_ARCHIVE" > "${KERNEL_ARCHIVE}.sha256"
    )
}


main() {
    mkdir -p "$SRC_DIR" "$WORK_DIR" "$ARTIFACT_DIR" "$DIST_DIR"

    build_uboot
    fetch_kernel
    configure_kernel
    build_kernel
    pack_kernel

    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'uboot_version=%s\n' "$UBOOT_VERSION" >> "$GITHUB_OUTPUT"
    fi

    log Kernel "编译与独立内核包导出完成 (Linux ${LINUX_VERSION}${LOCAL_VER})"
}

main "$@"
