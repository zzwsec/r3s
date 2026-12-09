#!/usr/bin/env bash
# 配置 Alpine 根文件系统：合入内核与 overlay，生成引导、fstab、主机信息、root 密码与 OpenRC 服务链接。
#
# 必需环境变量: BASE_DIR BUILD_DIR ROOTFS_DIR ROOT_PARTUUID LINUX_VERSION
# 可选环境变量: HOSTNAME TIMEZONE ROOT_PASSWORD GITHUB_REPO
set -euo pipefail

: "${BASE_DIR:?BASE_DIR 未设置}" \
  "${BUILD_DIR:?BUILD_DIR 未设置}" \
  "${ROOTFS_DIR:?ROOTFS_DIR 未设置}" \
  "${ROOT_PARTUUID:?ROOT_PARTUUID 未设置}" \
  "${LINUX_VERSION:?LINUX_VERSION 未设置}"

readonly R="$ROOTFS_DIR"
readonly KERNEL_STAGE="$BUILD_DIR/artifacts/kernel-stage"
# Bash 未收到外部导出的 HOSTNAME 时会自动填充宿主机名（未导出），用 printenv 区分真实传参
HOST_NAME="$(printenv HOSTNAME || true)"
readonly HOST_NAME="${HOST_NAME:-nanopi-r3s}"
readonly TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
readonly GITHUB_REPO="${GITHUB_REPO:-}"
readonly LAN_IP="192.168.5.1"
readonly DTB_NAME="rk3566-nanopi-r3s.dtb"
readonly CONSOLE="ttyS2"          # RK3566 UART2
readonly CONSOLE_BAUD="1500000"

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Rootfs] $*"; }

copy() { cp -a --no-preserve=ownership "$@"; }

# 用法: set_mode <mode> <rootfs 内相对路径>...
set_mode() {
    local mode="$1"
    shift
    chmod "$mode" "${@/#/$R/}"
}

# 用法: set_kv <file> <key> <value>
# 存在 KEY= 行则替换，否则追加。
set_kv() {
    local file="$1" key="$2" value="$3"
    if grep -q "^${key}=" "$file"; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        printf '%s=%s\n' "$key" "$value" >> "$file"
    fi
}

# 1. 合入带版本号的内核、设备树与内核模块（便于 upgrade-kernel 原子切换与双版本回退）
install_kernel() {
    log "合入 Linux ${LINUX_VERSION} 内核、设备树与模块"
    [[ -f "$KERNEL_STAGE/boot/Image" ]] || die "缺少内核镜像: $KERNEL_STAGE/boot/Image"

    mkdir -p "$R/boot/dtbs-${LINUX_VERSION}/rockchip" "$R/lib"
    copy "$KERNEL_STAGE/boot/Image" "$R/boot/Image-${LINUX_VERSION}"
    copy "$KERNEL_STAGE/boot/dtbs/rockchip/." "$R/boot/dtbs-${LINUX_VERSION}/rockchip/"
    if [[ -d "$KERNEL_STAGE/lib/modules" ]]; then
        copy "$KERNEL_STAGE/lib/modules" "$R/lib/"
    fi
}

# 2. 覆盖静态根文件系统配置，修正权限并填充模板占位符
apply_overlay() {
    log "覆盖 rootfs-overlay"
    copy "$BASE_DIR/rootfs-overlay/." "$R/"
    copy "$R/etc/skel/." "$R/root/"

    set_mode 755 \
        usr/local/sbin/{grow-root,pin-netnames,sqm-cake,upgrade-kernel} \
        etc/init.d/{grow-root,pin-netnames,sqm-cake,smartdns,mihomo,nezha-agent} \
        etc/ppp/ip-{up,down}.d/90-sqm-cake

    set_mode 600 \
        etc/nftables.nft \
        etc/ppp/peers/wan \
        etc/ppp/{chap,pap}-secrets

    set_mode 644 \
        etc/{dnsmasq.conf,motd,resolv.conf} \
        etc/chrony/chrony.conf \
        etc/conf.d/{dnsmasq,nftables,sqm-cake,syslog} \
        etc/dnsmasq.d/10-upstream.conf \
        etc/network/interfaces \
        etc/nftables.d/00-readme.nft \
        etc/smartdns/smartdns.conf \
        etc/ssh/sshd_config.d/99-router.conf \
        etc/sysctl.d/99-router.conf \
        etc/udhcpc/udhcpc.conf \
        {etc/skel,root}/{.bashrc,.bash_profile,.vimrc}

    # 仅替换 DEFAULT_REPO= 这一行，避免误改占位符校验逻辑
    if [[ -n "$GITHUB_REPO" ]]; then
        sed -i "s|^DEFAULT_REPO=.*|DEFAULT_REPO=\"${GITHUB_REPO}\"|" "$R/usr/local/sbin/upgrade-kernel"
    fi

    # 兼容 ppp 2.4 (rp-pppoe.so) 与 ppp 2.5+ (pppoe.so)
    local plugin="pppoe.so"
    if [[ -z "$(find "$R/usr/lib/pppd" -name pppoe.so -print -quit 2>/dev/null)" ]]; then
        plugin="rp-pppoe.so"
    fi
    sed -i "s|__PPPOE_PLUGIN__|${plugin}|g" "$R/etc/ppp/peers/wan"
}

# 3. 将 root 与新建用户的默认登录 Shell 设为 /bin/bash
set_default_shell() {
    log "默认 Shell 设为 /bin/bash"
    if [[ ! -f "$R/etc/shells" ]] || ! grep -Fqx /bin/bash "$R/etc/shells"; then
        printf '/bin/bash\n' >> "$R/etc/shells"
    fi
    sed -Ei 's|^(root:[^:]*:0:0:[^:]*:/root:).*$|\1/bin/bash|' "$R/etc/passwd"

    local useradd="$R/etc/default/useradd"
    mkdir -p "${useradd%/*}"
    if [[ -f "$useradd" ]]; then
        set_kv "$useradd" SHELL /bin/bash
    else
        cat > "$useradd" <<'EOF'
GROUP=100
HOME=/home
INACTIVE=-1
EXPIRE=
SHELL=/bin/bash
SKEL=/etc/skel
CREATE_MAIL_SPOOL=no
EOF
    fi
}

# 4. 配置 extlinux 引导与 /etc/fstab（固定 PARTUUID 挂载单分区 ext4）
write_boot_config() {
    log "生成 extlinux.conf 与 fstab (PARTUUID=${ROOT_PARTUUID})"
    mkdir -p "$R/boot/extlinux"
    cat > "$R/boot/extlinux/extlinux.conf" <<EOF
menu title NanoPi R3S Alpine Linux
default alpine
timeout 10

label alpine
    kernel /boot/Image-${LINUX_VERSION}
    fdt /boot/dtbs-${LINUX_VERSION}/rockchip/${DTB_NAME}
    append root=PARTUUID=${ROOT_PARTUUID} rootfstype=ext4 rootwait rw console=${CONSOLE},${CONSOLE_BAUD}n8 net.ifnames=0
EOF

    cat > "$R/etc/fstab" <<EOF
PARTUUID=${ROOT_PARTUUID}  /         ext4   defaults,noatime,nodiratime,commit=60  0 1
tmpfs                      /tmp      tmpfs  nosuid,nodev,mode=1777,size=25%        0 0
EOF
}

# 5. 主机名、hosts、时区与串口终端
configure_system() {
    log "主机名 ${HOST_NAME}，时区 ${TIMEZONE}"
    printf '%s\n' "$HOST_NAME" > "$R/etc/hostname"
    cat > "$R/etc/hosts" <<EOF
127.0.0.1   localhost.localdomain localhost
::1         localhost localhost.localdomain
${LAN_IP} ${HOST_NAME}
EOF

    local zone="$R/usr/share/zoneinfo/${TIMEZONE}"
    if [[ -f "$zone" ]]; then
        cp "$zone" "$R/etc/localtime"
        printf '%s\n' "$TIMEZONE" > "$R/etc/timezone"
    else
        echo "[WARN] 未找到时区 ${TIMEZONE}，保留默认设置" >&2
    fi

    if [[ -f "$R/etc/inittab" ]]; then
        sed -i "/${CONSOLE}/d" "$R/etc/inittab"
        cat >> "$R/etc/inittab" <<EOF

# Rockchip RK3566 UART2 debug console
${CONSOLE}::respawn:/sbin/getty -L ${CONSOLE_BAUD} ${CONSOLE} vt100
EOF
    fi
}

# 6. 写入 root 密码哈希（默认 admin，允许密钥与密码登录）
# 先落到变量再写回，避免边读边写同一文件。
set_root_password() {
    log "设置 root 密码"
    local hash shadow
    grep -q '^root:' "$R/etc/shadow" || die "$R/etc/shadow 中缺少 root 条目。"

    hash="$(printf '%s\n' "${ROOT_PASSWORD:-admin}" | openssl passwd -6 -stdin)" \
        || die "生成 root 密码哈希失败。"
    unset ROOT_PASSWORD

    shadow="$(awk -F: -v OFS=: -v h="$hash" '$1 == "root" {$2 = h} {print}' "$R/etc/shadow")"
    printf '%s\n' "$shadow" > "$R/etc/shadow"
}

# 用法: enable_runlevel <runlevel> <service>...
# 仅链接 rootfs 中实际存在的服务。
enable_runlevel() {
    local runlevel="$1" svc
    shift
    mkdir -p "$R/etc/runlevels/$runlevel"
    for svc in "$@"; do
        if [[ -x "$R/etc/init.d/$svc" ]]; then
            ln -sf "/etc/init.d/$svc" "$R/etc/runlevels/$runlevel/$svc"
        fi
    done
}

# 7. 配置 OpenRC 启动服务
# smartdns 与 dnsmasq 默认自启；mihomo、nezha-agent、sqm-cake 留待刷机后按需启用。
enable_services() {
    log "配置 OpenRC 服务"
    enable_runlevel sysinit  devfs dmesg mdev hwdrivers
    enable_runlevel boot     modules sysctl hostname bootmisc seedrng syslog \
                             grow-root pin-netnames nftables networking
    enable_runlevel default  chronyd smartdns dnsmasq sshd
    enable_runlevel shutdown mount-ro killprocs savecache
}


main() {
    [[ -d "$R" ]] || die "ROOTFS_DIR 不存在: $R"
    log "配置 Alpine 根文件系统 ($R)"

    install_kernel
    apply_overlay
    set_default_shell
    write_boot_config
    configure_system
    set_root_password
    enable_services

    log "配置完成。"
}

main "$@"
