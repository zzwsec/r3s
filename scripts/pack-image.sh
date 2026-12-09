#!/usr/bin/env bash
# 将根文件系统打包为紧凑 ext4，与 U-Boot 组装成 GPT SD 卡整盘镜像，压缩并生成 SHA256SUMS。
#
# 必需环境变量: WORK_STAGE ROOTFS_DIR BUILD_DIR DIST_DIR ROOT_PARTUUID ALPINE_VERSION LINUX_VERSION
# 可选环境变量: EXTRA_ROOTFS_MIB（ext4 额外预留空间，默认 64）
#
# 镜像布局（512 字节扇区）：
#   0      - 33     保护 MBR + 主 GPT
#   64     - ...    u-boot-rockchip.bin（idbloader + u-boot.itb）
#   32768  - ...    分区 1：alpine-root (ext4)，首次启动由 grow-root 扩容
#   末尾 4096 扇区   备份 GPT 余量
set -euo pipefail

: "${WORK_STAGE:?WORK_STAGE 未设置}" \
  "${ROOTFS_DIR:?ROOTFS_DIR 未设置}" \
  "${BUILD_DIR:?BUILD_DIR 未设置}" \
  "${DIST_DIR:?DIST_DIR 未设置}" \
  "${ROOT_PARTUUID:?ROOT_PARTUUID 未设置}" \
  "${ALPINE_VERSION:?ALPINE_VERSION 未设置}" \
  "${LINUX_VERSION:?LINUX_VERSION 未设置}"

readonly EXTRA_ROOTFS_MIB="${EXTRA_ROOTFS_MIB:-64}"
readonly R="$ROOTFS_DIR"
readonly UBOOT_BIN="$BUILD_DIR/artifacts/u-boot-rockchip.bin"
readonly ROOTFS_IMG="$WORK_STAGE/rootfs.ext4"
readonly IMG_NAME="nanopi-r3s-alpine-${ALPINE_VERSION}-linux-${LINUX_VERSION}.img"
readonly SD_IMG="$WORK_STAGE/$IMG_NAME"

readonly ROOT_LABEL="alpine-root"
readonly UBOOT_SECTOR=64
readonly PART1_START_SECTOR=32768   # 16 MiB 留白区，容纳 GPT 与 U-Boot
readonly GPT_TAIL_SECTORS=4096      # 2 MiB 尾部余量，容纳备份 GPT
readonly LINUX_ROOT_ARM64_GUID="B921B045-1DF0-41C3-AF44-4C6F280D3FAE"

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Image] $*"; }

# 用法: sectors_of <file>  输出文件占用的 512 字节扇区数（向上取整）。
sectors_of() {
    local bytes
    bytes="$(stat -c %s "$1")" || return 1
    echo $(( (bytes + 511) / 512 ))
}

# 用法: write_at <file> <sector>  将文件写入镜像指定扇区，不截断镜像。
write_at() {
    dd if="$1" of="$SD_IMG" bs=512 seek="$2" conv=notrunc status=none
}

# 1. 生成紧凑 ext4 根文件系统
# 大小 = 实际占用 + 25% inode/元数据余量 + EXTRA_ROOTFS_MIB + 16 MiB 日志，向上对齐到 4 MiB。
build_rootfs_image() {
    local used_kib size_mib rc=0
    read -r used_kib _ < <(du -sk --apparent-size "$R")
    [[ "$used_kib" =~ ^[0-9]+$ ]] || die "无法统计根文件系统大小: $R"

    size_mib=$(( used_kib / 1024 + used_kib / 4096 + EXTRA_ROOTFS_MIB + 16 ))
    size_mib=$(( (size_mib + 3) / 4 * 4 ))
    log "生成紧凑 ext4 根文件系统 (${size_mib} MiB)"

    rm -f -- "$ROOTFS_IMG"
    truncate -s "${size_mib}M" "$ROOTFS_IMG"
    mkfs.ext4 -q -F -b 4096 -m 0 -L "$ROOT_LABEL" -d "$R" "$ROOTFS_IMG"

    # e2fsck: 0 = 无错误，1 = 已修复，>1 = 失败
    e2fsck -fy "$ROOTFS_IMG" > /dev/null 2>&1 || rc=$?
    (( rc <= 1 )) || die "e2fsck 校验失败 (exit=${rc})。"
}

# 2. 组装 GPT SD 卡整盘镜像
assemble_sd_image() {
    local rootfs_sectors uboot_sectors
    [[ -s "$UBOOT_BIN" ]] || die "缺少 U-Boot 镜像: $UBOOT_BIN"
    uboot_sectors="$(sectors_of "$UBOOT_BIN")"
    (( UBOOT_SECTOR + uboot_sectors <= PART1_START_SECTOR )) \
        || die "U-Boot (${uboot_sectors} 扇区) 超出分区前留白区。"
    rootfs_sectors="$(sectors_of "$ROOTFS_IMG")"

    log "组装 GPT SD 卡整盘镜像 (${IMG_NAME})"
    rm -f -- "$SD_IMG"
    truncate -s $(( (PART1_START_SECTOR + rootfs_sectors + GPT_TAIL_SECTORS) * 512 )) "$SD_IMG"

    sfdisk --quiet "$SD_IMG" <<EOF
label: gpt
first-lba: 34
start=${PART1_START_SECTOR}, size=${rootfs_sectors}, type=${LINUX_ROOT_ARM64_GUID}, uuid=${ROOT_PARTUUID}, name="${ROOT_LABEL}", attrs="LegacyBIOSBootable"
EOF

    write_at "$UBOOT_BIN" "$UBOOT_SECTOR"
    write_at "$ROOTFS_IMG" "$PART1_START_SECTOR"
    sgdisk -v "$SD_IMG" > /dev/null || die "GPT 分区表校验失败。"
}

# 3. 压缩镜像、生成校验文件，并把产物属主交还给 sudo 调用者
publish_image() {
    log "压缩镜像 (${IMG_NAME}.xz)"
    mkdir -p "$DIST_DIR"
    xz -T0 -6 -c "$SD_IMG" > "$DIST_DIR/${IMG_NAME}.xz"
    (
        cd "$DIST_DIR"
        sha256sum "${IMG_NAME}.xz" > SHA256SUMS
    )

    if [[ -n "${SUDO_UID:-}" && -n "${SUDO_GID:-}" ]]; then
        chown -- "${SUDO_UID}:${SUDO_GID}" "$DIST_DIR" "$DIST_DIR"/*
    fi
}


main() {
    [[ -d "$R" ]] || die "ROOTFS_DIR 不存在: $R"

    build_rootfs_image
    assemble_sd_image
    publish_image

    log "镜像打包完成: $DIST_DIR/${IMG_NAME}.xz"
}

main "$@"
