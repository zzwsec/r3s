#!/usr/bin/env bash
# 在私有挂载命名空间中解压 Alpine minirootfs，chroot 安装软件包，并放入附加 ARM64 二进制工具。
#
# 必需环境变量: WORK_STAGE ROOTFS_DIR ALPINE_VERSION
#
# 上游参考：
#   Alpine minirootfs: https://alpinelinux.org/downloads/
#   SmartDNS:          https://github.com/pymumu/smartdns
#   Mihomo:            https://github.com/MetaCubeX/mihomo
#   Nezha Agent:       https://github.com/nezhahq/agent
#   NextTrace:         https://github.com/nxtrace/NTrace-core
#   tcping:            https://github.com/pouriyajamshidi/tcping
set -euo pipefail

: "${WORK_STAGE:?WORK_STAGE 未设置}" \
  "${ROOTFS_DIR:?ROOTFS_DIR 未设置}" \
  "${ALPINE_VERSION:?ALPINE_VERSION 未设置}"

# 在私有挂载命名空间中重新执行自身：其中的 bind/proc 挂载随进程退出自动释放，不污染宿主。
if [[ -z "${_R3S_MOUNT_NS:-}" ]]; then
    exec unshare --mount --propagation private \
        env _R3S_MOUNT_NS=1 bash "${BASH_SOURCE[0]}" "$@"
fi

readonly R="$ROOTFS_DIR"
readonly ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
readonly ALPINE_RUNTIME_MIRROR="https://mirrors.cernet.edu.cn/alpine"
readonly ALPINE_BRANCH="v${ALPINE_VERSION%.*}"
readonly GH="https://github.com"

readonly PACKAGES=(
    # 基础系统
    alpine-base tzdata chrony util-linux kmod usbutils linux-firmware-rtl_nic
    shadow setpriv ca-certificates openssl openssh ncurses
    # Shell 与常用工具
    bash bash-completion coreutils openrc-bash-completion apk-tools-bash-completion
    vim tmux less tree file jq fastfetch htop procps-ng sysstat lsof logrotate
    # 磁盘与文件系统
    lsblk blkid findmnt sfdisk sgdisk partx e2fsprogs e2fsprogs-extra fstrim wipefs
    # 压缩归档
    tar gzip xz zstd unzip
    # 网络与路由
    ifupdown-ng-iproute2 ifupdown-ng-ppp iproute2 iproute2-ss iproute2-tc bridge
    ppp ppp-pppoe ethtool nftables conntrack-tools dnsmasq
    # 网络诊断
    bind-tools curl wget rsync iputils netcat-openbsd nmap tcpdump mtr iftop iperf3
)

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Rootfs] $*"; }

curl_safe() {
    curl -sS --retry 3 --retry-connrefused --connect-timeout 10 --speed-limit 1024 --speed-time 30 "$@"
}

# 用法: fetch <url> <output>
fetch() { curl_safe -fL "$1" -o "$2"; }

in_rootfs() {
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root chroot "$R" "$@"
}

# 用法: github_latest_tag <owner/repo>
# 通过 releases/latest 的重定向地址解析最新 tag，不消耗 API 配额。
github_latest_tag() {
    local url tag
    url="$(curl_safe -fL -o /dev/null -w '%{url_effective}' "$GH/$1/releases/latest")" || return 1
    tag="${url##*/}"
    [[ -n "$tag" && "$tag" != latest ]] || return 1
    printf '%s\n' "$tag"
}

# 1. 下载、校验并解压 minirootfs
extract_minirootfs() {
    local archive="alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz"
    local url="${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/aarch64/${archive}"

    log "下载并校验 Alpine ${ALPINE_VERSION} (ARM64) minirootfs"
    fetch "$url" "$WORK_STAGE/$archive"
    fetch "${url}.sha256" "$WORK_STAGE/${archive}.sha256"
    (cd "$WORK_STAGE" && sha256sum -c "${archive}.sha256") || die "minirootfs 校验失败。"

    mkdir -p "$R"
    tar --numeric-owner -xzpf "$WORK_STAGE/$archive" -C "$R"
}

# 2. 挂载 /dev、/proc 并在 chroot 中安装软件包；完成后切换为国内镜像源
install_packages() {
    mkdir -p "$R/dev" "$R/proc"
    mount --bind /dev "$R/dev"
    mount -t proc proc "$R/proc"
    cp -L /etc/resolv.conf "$R/etc/resolv.conf"

    printf '%s/%s/%s\n' \
        "$ALPINE_MIRROR" "$ALPINE_BRANCH" main \
        "$ALPINE_MIRROR" "$ALPINE_BRANCH" community > "$R/etc/apk/repositories"

    log "安装 Alpine 软件包 (${#PACKAGES[@]} 个)"
    in_rootfs /sbin/apk add --no-cache "${PACKAGES[@]}"

    rm -f -- "$R/etc/resolv.conf" "$R/run/openrc/softlevel"
    sed -i "s|^${ALPINE_MIRROR}/|${ALPINE_RUNTIME_MIRROR}/|" "$R/etc/apk/repositories"
}

# 3. 安装上游发布的 ARM64 二进制工具
install_binaries() {
    local mihomo_tag
    log "安装附加 ARM64 二进制工具"
    mkdir -p "$R/etc/smartdns/conf.d" "$R/etc/mihomo" "$R/etc/nezha-agent" "$R/usr/local/bin"

    # SmartDNS
    fetch "$GH/pymumu/smartdns/releases/latest/download/smartdns-aarch64" "$R/usr/sbin/smartdns"
    fetch "https://raw.githubusercontent.com/pymumu/smartdns/HEAD/etc/smartdns/smartdns.conf" \
        "$R/etc/smartdns/smartdns.conf.example"

    # Mihomo（资源文件名带版本号，需先解析 tag）
    mihomo_tag="$(github_latest_tag MetaCubeX/mihomo)" || die "无法解析 Mihomo 最新版本。"
    curl_safe -fL "$GH/MetaCubeX/mihomo/releases/download/${mihomo_tag}/mihomo-linux-arm64-${mihomo_tag}.gz" \
        | gzip -dc > "$R/usr/bin/mihomo"

    # Nezha Agent
    fetch "$GH/nezhahq/agent/releases/latest/download/nezha-agent_linux_arm64.zip" "$WORK_STAGE/nezha.zip"
    unzip -o -q "$WORK_STAGE/nezha.zip" nezha-agent -d "$R/usr/local/bin"
    rm -f -- "$WORK_STAGE/nezha.zip"

    # NextTrace
    fetch "$GH/nxtrace/NTrace-core/releases/latest/download/nexttrace_linux_arm64" \
        "$R/usr/local/bin/nexttrace"

    # tcping
    curl_safe -fL "$GH/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-arm64-static.tar.gz" \
        | tar -xz --no-same-owner -C "$R/usr/local/bin" tcping

    chmod 0755 "$R/usr/sbin/smartdns" "$R/usr/bin/mihomo" \
        "$R/usr/local/bin/"{nezha-agent,nexttrace,tcping}
    log "Mihomo ${mihomo_tag} 等附加工具安装完成"
}

# 用法: add_system_user <name> <home>
# 由 BusyBox 分配系统账号的 UID 和 GID。
add_system_user() {
    in_rootfs /bin/busybox addgroup -S "$1"
    in_rootfs /bin/busybox adduser -S -D -H -h "$2" -s /sbin/nologin -G "$1" "$1"
}

# 4. 创建服务账号并调整配置目录属主
create_service_users() {
    log "创建服务账号 smartdns / nezha"
    add_system_user smartdns /var/lib/smartdns
    add_system_user nezha /etc/nezha-agent

    in_rootfs /bin/busybox chown root:smartdns /etc/smartdns /etc/smartdns/conf.d
    in_rootfs /bin/busybox chown root:nezha /etc/nezha-agent
    chmod 0750 "$R/etc/nezha-agent"
}


main() {
    extract_minirootfs
    install_packages
    install_binaries
    create_service_users
    log "Alpine ${ALPINE_VERSION} 根文件系统安装完成。"
}

main "$@"
