# NanoPi R3S 备忘录

[下载固件](https://github.com/zzwsec/r3s/releases/latest) · [接线与默认配置](README.md)

## 💾 写卡与登录

用 Raspberry Pi Imager 或 balenaEtcher 将 `.img.xz` 写入 microSD。首次启动自动扩容。

<details>
<summary>Linux 命令行写卡</summary>

同名 `.sha256` 放在镜像旁。先卸载卡上所有分区，`disk` 填整盘设备，写入会覆盖全盘。

```bash
(
    set -eo pipefail
    image='nanopi-r3s-<alpine>-<linux>.img.xz'
    disk=/dev/sdX
    sha256sum -c "${image}.sha256"
    xz -dc "$image" | sudo dd of="$disk" bs=4M conv=fsync status=progress
)
```

</details>

电脑接 `eth1`，执行 `ssh root@192.168.5.1`。初始密码 `admin`，登录后用 `passwd` 修改。

<details>
<summary>检查扩容、网口与服务</summary>

```sh
uname -r
df -h /
cat /var/log/grow-root.log
ip -br addr
for nic in eth0 eth1; do
    readlink -f "/sys/class/net/$nic/device"
    ethtool "$nic" | grep -E 'Speed|Duplex|Link detected'
done
rc-status
chronyc sources
nft list ruleset
```

</details>

## 🔌 网络模式

| 模式 | `eth0` | `eth1` | LAN DHCP |
| --- | --- | --- | --- |
| PPPoE（默认） | 拨号，出口 `ppp0` | `192.168.5.1` | R3S |
| DHCP | 向上级获取 IPv4 | `192.168.5.1` | R3S |
| 旁路由（仅 IPv4） | 停用 | `192.168.5.2` | 硬路由 |

### PPPoE 主路由

`eth0` 接光猫。替换以下文件中的占位符，权限保持 `0600`。

| 文件 | 填写内容 |
| --- | --- |
| [`/etc/ppp/peers/wan`](rootfs-overlay/etc/ppp/peers/wan) | `user` 后的宽带账号 |
| [`/etc/ppp/chap-secrets`](rootfs-overlay/etc/ppp/chap-secrets) | 同一账号和密码 |
| [`/etc/ppp/pap-secrets`](rootfs-overlay/etc/ppp/pap-secrets) | 同上 |

```sh
ifdown -f ppp0
ifup ppp0
```

拨号成功后检查地址、默认路由和 DNS。

```sh
ip -br addr show ppp0
ip -4 route show default
ip -6 route show default
dig +short @127.0.0.1 mirrors.cernet.edu.cn
```

[wan-pre-up](rootfs-overlay/etc/ppp/wan-pre-up) 每次拨号都为 `ppp0` 开启 RA 接收，通过 SLAAC 获取 IPv6 地址。仅提供 DHCPv6-PD 的线路需另配 PD 客户端。

### 切换模式

以下命令适用于默认网段 `192.168.5.0/24`。若已启用 [CAKE](#出口参数) 或 [Mihomo TUN](#mihomo-tun)，同步调整对应参数。改完执行 `reboot`，用表中的 `eth1` 地址登录。

<details>
<summary>PPPoE 主路由 → DHCP 主路由</summary>

`eth0` 接上级路由器的 LAN，上级网段与 `192.168.5.0/24` 错开。从旁路由切换时，先执行下方切回 PPPoE 的命令，中间不用重启。

```sh
sed -i '
  s/^auto ppp0$/#auto ppp0/
  s/^iface eth0 inet manual$/iface eth0 inet dhcp/
  s/eth0\.accept_ra=0/eth0.accept_ra=2/
' /etc/network/interfaces
sed -i 's/^define WAN_IF = .*/define WAN_IF = "eth0"/' /etc/nftables.nft
```

重启后用 `ip -br addr show eth0` 检查地址。IPv4 走 DHCP，IPv6 接收上级 RA。本机 DNS 仍为 `127.0.0.1`。

</details>

<details>
<summary>主路由 → 单口旁路由</summary>

硬路由用 `192.168.5.1`，DHCP 地址池排除 `192.168.5.2`。为避免 IPv6 绕过 R3S，在硬路由上关闭 IPv6（含透传），或只在走旁路由的设备上关闭 IPv6。

电脑直连 R3S 的 `eth1`，执行以下命令。重启后将 `eth1` 接到硬路由的 LAN 口，`eth0` 留空。

```sh
sed -Ei '
  s/^auto (eth0|ppp0)$/#&/
  s/eth1\.accept_ra=0/eth1.disable_ipv6=1/
  s|192\.168\.5\.1/24|192.168.5.2/24|
  s|address fd00:2000:1108:5::1/64|gateway 192.168.5.1|
' /etc/network/interfaces
sed -i 's/^192\.168\.5\.1 /192.168.5.2 /' /etc/hosts
sed -i 's/^dhcp-/#off &/;s/^enable-ra$/filter-AAAA/' /etc/dnsmasq.conf
sed -i 's/^define IPV4_OUT = .*/define IPV4_OUT = $LAN_IF/' \
    /etc/nftables.nft
```

若已启用 CAKE，重启前执行 `rc-update del sqm-cake default`。

R3S 仅转发 IPv4，关闭 DHCP 服务和 RA，dnsmasq 过滤 AAAA。需要走旁路由的设备把 IPv4 网关和 DNS 都设为 `192.168.5.2`，其余设备保持自动获取。

</details>

<details>
<summary>DHCP 主路由 / 旁路由 → PPPoE 主路由</summary>

从旁路由切回时，电脑临时设为 `192.168.5.3/24`，直连 `eth1` 登录 `192.168.5.2`。原有拨号账号和密码保留。

```sh
sed -Ei '
  s/^#auto (eth0|ppp0)$/auto \1/
  s/^iface eth0 inet dhcp$/iface eth0 inet manual/
  s/eth0\.accept_ra=2/eth0.accept_ra=0/
  s/eth1\.disable_ipv6=1/eth1.accept_ra=0/
  s|192\.168\.5\.2/24|192.168.5.1/24|
  s|gateway 192\.168\.5\.1|address fd00:2000:1108:5::1/64|
' /etc/network/interfaces
sed -i 's/^192\.168\.5\.2 /192.168.5.1 /' /etc/hosts
sed -i 's/^#off //;s/^filter-AAAA$/enable-ra/' /etc/dnsmasq.conf
sed -i '
  s/^define WAN_IF = .*/define WAN_IF = "ppp0"/
  s/^define IPV4_OUT = .*/define IPV4_OUT = $WAN_IF/
' /etc/nftables.nft
```

</details>

## 🔄 内核升级

运行 `upgrade-kernel`。提示 `Reboot to load` 后手动重启。连续升级保留正在运行的内核，重装同版本沿用原回退项。

| 命令 | 用途 |
| --- | --- |
| `upgrade-kernel --force` | 重装同版本 |
| `upgrade-kernel --allow-downgrade` | 允许降级 |
| `R3S_REPO=owner/repo upgrade-kernel` | 临时切换仓库 |
| `R3S_GITHUB_PROXY=https://mirror upgrade-kernel` | 为附件 URL 加前缀 |

<details>
<summary>从串口或读卡器回退</summary>

使用 Debug UART2，TX/RX 交叉、GND 相连，不接 VCC。

```sh
picocom -b 1500000 /dev/ttyUSB0
```

在 U-Boot 菜单选择 `alpine-prev`。也可以把卡挂到电脑，确认 `/boot/extlinux/extlinux.conf` 中有 `alpine-prev`，再把 `default alpine` 改成 `default alpine-prev`。

</details>

## ⚙️ CAKE SQM

编辑 [`/etc/conf.d/sqm-cake`](rootfs-overlay/etc/conf.d/sqm-cake)。下表为推荐值，单位 kbit/s。`0` 关闭对应方向。

| 套餐（下行 / 上行） | `SQM_DOWNLINK_KBIT` | `SQM_UPLINK_KBIT` |
| --- | ---: | ---: |
| 500M / 50M | `450000` | `45000` |
| 1000M / 50M | `900000` | `45000` |

### 出口参数

| 出口 | `SQM_DEV` | `SQM_OVERHEAD` | `SQM_MPU` |
| --- | --- | --- | --- |
| PPPoE（默认） | `ppp0` | 34 | 64 |
| DHCP（无 VLAN 的以太网） | `eth0` | 38 | 84 |

```sh
rc-update add sqm-cake default
rc-service sqm-cake restart
/usr/local/sbin/sqm-cake status
```

## 🌐 Mihomo 与 DNS

默认由 [dnsmasq](rootfs-overlay/etc/dnsmasq.conf) 处理本地记录，其余查询转给 [SmartDNS](rootfs-overlay/etc/smartdns/smartdns.conf)（`127.0.0.1:6053`）。

<details>
<summary>固定租约与内网域名</summary>

主路由在 `/etc/dnsmasq.d/lan.conf` 添加本地记录。旁路由的固定租约在硬路由上设置。

```ini
dhcp-host=02:00:00:00:00:09,192.168.5.9,nas,infinite
address=/nas.example.com/192.168.5.9
local=/nas.example.com/
```

修改后执行 `dnsmasq --test && rc-service dnsmasq restart`。在 LAN 客户端查询，以下两条都应返回 `192.168.5.9`。

```sh
dig +short @192.168.5.1 nas.example.com A
dig +short +tcp @fd00:2000:1108:5::1 nas.example.com A
```

`address` 也匹配子域名，`local` 阻止 AAAA 等查询转发到上游。

</details>

### Mihomo TUN

在 `/etc/mihomo/config.yaml` 中将 `dns.listen` 设为 `127.0.0.1:1053`。启用 DNS 劫持时，把 R3S 的 LAN 地址加入 [`tun.route-exclude-address`](https://wiki.metacubex.one/config/inbound/tun/#route-exclude-address)，让发往该地址的查询先到 dnsmasq。

| 模式 | 排除地址 | `ipv6` 和 `dns.ipv6` |
| --- | --- | --- |
| PPPoE / DHCP 主路由 | `192.168.5.1/32`、`fd00:2000:1108:5::1/128` | `true` |
| 单口旁路由 | `192.168.5.2/32` | `false` |

切换模式时保留其他排除项。若 `bind-address` 或 `external-controller` 绑定了 LAN 地址，一并更新。

将 `id -u smartdns` 和 `id -u nezha` 的结果加入 [`tun.exclude-uid`](https://wiki.metacubex.one/config/inbound/tun/#exclude-uid)。双栈 Fake-IP 的 `dns.fake-ip-range6` 可设为 `2001:2::/48`。

```sh
mihomo -t -d /etc/mihomo &&
    rc-update add mihomo default &&
    rc-service mihomo start
```

确认 `dig +short @127.0.0.1 -p 1053 example.com` 返回地址，再将 dnsmasq 切到 Mihomo。

```sh
sed -i '/^server=/s/#6053$/#1053/' /etc/dnsmasq.conf
dnsmasq --test && rc-service dnsmasq restart
dig +short @127.0.0.1 example.com
dig +short @127.0.0.1 example.com AAAA
```

修改 Mihomo 配置后用 `rc-service mihomo reload` 重载。切回 SmartDNS 时将端口改回 `6053`，重启 dnsmasq。

## 📡 Nezha Agent

将 [Agent 配置](https://nezha.wiki/guide/agent.html) 写入 `/etc/nezha-agent/config.yml`。OpenRC 以 `nezha` 用户运行，仅授予 `cap_net_raw`。

```sh
chown root:nezha /etc/nezha-agent/config.yml
chmod 640 /etc/nezha-agent/config.yml
rc-update add nezha-agent default
rc-service nezha-agent start
```

## 📦 维护与备份

升级软件包用 `apk upgrade -U`。在电脑上备份，旁路由将 SSH 地址换成 `192.168.5.2`。备份含宽带和服务凭据。

```bash
umask 077
ssh root@192.168.5.1 'tar -C /etc -czf - \
    hosts network/interfaces udhcpc/udhcpc.conf \
    dnsmasq.conf dnsmasq.d nftables.nft nftables.d \
    chrony/chrony.conf conf.d/sqm-cake smartdns mihomo nezha-agent ppp' \
    > "r3s-$(date +%Y%m%d-%H%M%S).tar.gz"
```

<details>
<summary>查连接、租约与日志</summary>

```sh
conntrack -C
conntrack -L
ss -tin
cat /var/lib/misc/dnsmasq.leases
tail -f /var/log/messages
```

</details>

<details>
<summary>换大卡后再次扩容</summary>

```sh
rm -f /var/lib/grow-root.done
/usr/local/sbin/grow-root
df -h /
```

</details>

<details>
<summary>交换 WAN 和 LAN</summary>

同步调整 `/etc/network/interfaces`、`/etc/ppp/peers/wan`、`/etc/dnsmasq.conf` 和 `/etc/nftables.nft` 中的网口名。DHCP 上网时，把 `/etc/udhcpc/udhcpc.conf` 的 `NO_DNS` 改为新 WAN 口。CAKE 绑定物理口时也要调整 `SQM_DEV`。

</details>
