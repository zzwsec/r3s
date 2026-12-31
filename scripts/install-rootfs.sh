#!/usr/bin/env bash
set -euo pipefail

: "${WORK_STAGE:?WORK_STAGE 未设置}" \
  "${ROOTFS_DIR:?ROOTFS_DIR 未设置}" \
  "${ALPINE_VERSION:?ALPINE_VERSION 未设置}"

# Keep /dev and /proc mounts private to this build.
if [[ -z "${_R3S_MOUNT_NS:-}" ]]; then
    exec unshare --mount --propagation private \
        env _R3S_MOUNT_NS=1 bash "${BASH_SOURCE[0]}" "$@"
fi

readonly R="$ROOTFS_DIR"
readonly ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
readonly ALPINE_RUNTIME_MIRROR="https://mirrors.cernet.edu.cn/alpine"
readonly ALPINE_BRANCH="v${ALPINE_VERSION%.*}"
readonly GH="https://github.com"
readonly LRZSZ_VERSION="0.13.1"
readonly LRZSZ_URL="https://ohse.de/uwe/releases/lrzsz-${LRZSZ_VERSION}.tar.gz"

readonly PACKAGES=(
    # Base system
    alpine-base tzdata chrony util-linux kmod usbutils linux-firmware-rtl_nic
    shadow setpriv ca-certificates openssl openssh ncurses
    # Shell
    bash bash-completion coreutils openrc-bash-completion apk-tools-bash-completion
    vim tmux less tree file jq fastfetch htop procps-ng sysstat lsof logrotate
    # Storage
    lsblk blkid findmnt sfdisk sgdisk partx e2fsprogs e2fsprogs-extra fstrim wipefs
    # Archives
    tar gzip xz zstd unzip
    # Networking
    ifupdown-ng-iproute2 ifupdown-ng-ppp iproute2 iproute2-ss iproute2-tc bridge
    ppp ppp-pppoe ethtool nftables conntrack-tools dnsmasq
    # Diagnostics
    bind-tools curl wget rsync iputils netcat-openbsd nmap tcpdump mtr iftop iperf3
)

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Rootfs] $*"; }

# Retry only when curl can rewind the output file.
fetch() {
    curl -fsSL --connect-timeout 10 -Y 1024 --retry 3 -o "$2" "$1"
}

in_rootfs() {
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root chroot "$R" "$@"
}

# Follow the release redirect without using GitHub API quota.
github_latest_tag() {
    local url tag
    url="$(curl -fsSL -m 15 -o /dev/null -w '%{url_effective}' "$GH/$1/releases/latest")" || return 1
    tag="${url##*/}"
    [[ -n "$tag" && "$tag" != latest ]] || return 1
    printf '%s\n' "$tag"
}

# https://alpinelinux.org/downloads/
extract_minirootfs() {
    local archive="alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz"
    local url="${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/aarch64/${archive}"

    log "下载并校验 Alpine ${ALPINE_VERSION} (ARM64) minirootfs"
    fetch "$url" "$WORK_STAGE/$archive"
    fetch "${url}.sha256" "$WORK_STAGE/${archive}.sha256"
    (cd "$WORK_STAGE" && sha256sum -c "${archive}.sha256") || die "minirootfs 校验失败"

    mkdir -p "$R"
    tar --numeric-owner -xzpf "$WORK_STAGE/$archive" -C "$R"
    rm -- "$WORK_STAGE/$archive" "$WORK_STAGE/$archive.sha256"
}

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
}

# https://ohse.de/uwe/software/lrzsz.html
build_lrzsz() {
    local archive="lrzsz-${LRZSZ_VERSION}.tar.gz"
    local src_dir="/tmp/lrzsz-${LRZSZ_VERSION}"
    local jobs
    jobs="$(nproc)"

    log "源码编译安装 lrzsz ${LRZSZ_VERSION}"
    fetch "$LRZSZ_URL" "$WORK_STAGE/$archive"

    rm -rf -- "$R$src_dir"
    tar --no-same-owner -xzf "$WORK_STAGE/$archive" -C "$R/tmp"
    rm -f -- "$WORK_STAGE/$archive"

    in_rootfs /sbin/apk add --no-cache --virtual .build-deps build-base
    in_rootfs /bin/sh -eu -c '
        cd "$1"
        LDFLAGS="-s" ./configure --prefix=/usr/local --disable-nls
        make -j"$2"
        make install
    ' _ "$src_dir" "$jobs"

    [[ -x "$R/usr/local/bin/lrz" && -x "$R/usr/local/bin/lsz" ]] || die "lrzsz 编译产物缺失"
    ln -sf lrz "$R/usr/local/bin/rz"
    ln -sf lsz "$R/usr/local/bin/sz"

    rm -rf -- "$R$src_dir"
    in_rootfs /sbin/apk del .build-deps
}

finalize_apk() {
    rm -f -- "$R/etc/resolv.conf" "$R/run/openrc/softlevel"
    sed -i "s|^${ALPINE_MIRROR}/|${ALPINE_RUNTIME_MIRROR}/|" "$R/etc/apk/repositories"
}

install_binaries() {
    local mihomo_tag
    log "安装附加 ARM64 二进制工具"
    mkdir -p "$R/etc/smartdns/conf.d" "$R/etc/mihomo" "$R/etc/nezha-agent"

    # https://pymumu.github.io/smartdns/
    fetch "$GH/pymumu/smartdns/releases/latest/download/smartdns-aarch64" "$R/usr/sbin/smartdns"
    fetch "https://raw.githubusercontent.com/pymumu/smartdns/HEAD/etc/smartdns/smartdns.conf" \
        "$R/etc/smartdns/smartdns.conf.example"

    # https://wiki.metacubex.one/
    mihomo_tag="$(github_latest_tag MetaCubeX/mihomo)" || die "无法解析 Mihomo 最新版本"
    curl -fsSL --connect-timeout 10 -Y 1024 "$GH/MetaCubeX/mihomo/releases/download/${mihomo_tag}/mihomo-linux-arm64-${mihomo_tag}.gz" \
        | gzip -dc > "$R/usr/bin/mihomo"

    # https://nezha.wiki/guide/agent.html
    fetch "$GH/nezhahq/agent/releases/latest/download/nezha-agent_linux_arm64.zip" "$WORK_STAGE/nezha.zip"
    unzip -o -q "$WORK_STAGE/nezha.zip" nezha-agent -d "$R/usr/local/bin"
    rm -f -- "$WORK_STAGE/nezha.zip"

    fetch "$GH/nxtrace/NTrace-core/releases/latest/download/nexttrace_linux_arm64" \
        "$R/usr/local/bin/nexttrace"

    curl -fsSL --connect-timeout 10 -Y 1024 "$GH/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-arm64-static.tar.gz" \
        | tar -xz --no-same-owner -C "$R/usr/local/bin" tcping

    chmod 0755 "$R/usr/sbin/smartdns" "$R/usr/bin/mihomo" \
        "$R/usr/local/bin/"{nezha-agent,nexttrace,tcping}
    log "Mihomo ${mihomo_tag} 等附加工具安装完成"
}

add_system_user() {
    in_rootfs /bin/busybox addgroup -S "$1"
    in_rootfs /bin/busybox adduser -S -D -H -h "$2" -s /sbin/nologin -G "$1" "$1"
}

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
    build_lrzsz
    finalize_apk
    install_binaries
    create_service_users
    log "Alpine ${ALPINE_VERSION} 根文件系统安装完成"
}

main "$@"
