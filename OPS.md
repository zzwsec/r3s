# NanoPi R3S 管理手册

[首次装机](README.md) · [Alpine](#system) · [拨号](#ppp) · [切换模式](#modes) · [DNS 与 DHCP](#dns) · [防火墙](#firewall) · [Mihomo](#proxy) · [Docker](#docker) · [Nezha](#agent) · [内核升级](#upgrade) · [系统恢复](#rescue) · [硬件与启动](#build)

除系统恢复外，命令均在 R3S 上以 root 身份执行。

---

<a name="system"></a>

## 🐧 Alpine 系统管理

### [OpenRC](https://docs.alpinelinux.org/openrc.html) 服务管理

```sh
# 查看服务状态
rc-status

# 列出异常退出的服务
rc-status -c

# 查看各运行级别启用的服务
rc-update show
```

| 操作 | 命令（以 SmartDNS 为例） |
| --- | --- |
| 查看状态 | `rc-service smartdns status` |
| 立即启动 | `rc-service smartdns start` |
| 重启 | `rc-service smartdns restart` |
| 开机启动 | `rc-update add smartdns default` |
| 取消自启 | `rc-update del smartdns default` |

`rc-update` 不会立即启动或停止服务。

### 磁盘、内存、负载与温度

```sh
# 查看根分区的空间使用情况
df -h /

# 查看内存和交换空间
free -h

# 查看运行时间和平均负载
uptime

# 读取各温区的温度，换算为摄氏度
for z in /sys/class/thermal/thermal_zone*; do
    printf '%s ' "$(cat "$z/type")"
    awk '{printf "%.1f °C\n", $1/1000}' "$z/temp"
done
```

### 软件包管理

| 操作 | 命令 |
| --- | --- |
| 查询版本和来源 | `apk policy chrony` |
| 刷新索引 | `apk update` |
| 预览升级 | `apk upgrade --simulate` |
| 升级软件包 | `apk upgrade` |
| 安装软件包 | `apk add <包名>` |

固件内核需[单独升级](#upgrade)。

### 网络连接与日志

| 查看内容 | 命令 |
| --- | --- |
| 连接跟踪表的当前条目数 | `conntrack -C` |
| 连接跟踪表 | `conntrack -L` |
| TCP 拥塞控制与 RTT | `ss -tin` |
| DHCP 租约 | `cat /var/lib/misc/dnsmasq.leases` |
| 最近 50 行系统日志 | `tail -n 50 /var/log/messages` |
| 最近 30 行内核日志 | `dmesg \| tail -n 30` |
| 实时查看系统日志 | `tail -f /var/log/messages` |

> [!TIP]
> **建议保持默认配置（BBR + `fq`，不限速）。** 实测 PPPoE 多连接下载时，软中断集中在 CPU0，启用下行 CAKE 后吞吐量下降。若上传满载时延迟明显升高，可只限制上传带宽。

---

<a name="ppp"></a>

## 🔌 PPPoE 拨号与重连

```mermaid
flowchart LR
    A["OpenRC networking"] --> B["ifupdown-ng 启用 eth0"]
    B --> C["post-up 执行 pon wan"]
    C --> D["pppd 通过 eth0 拨号"]
    D --> E["建立 ppp0 和默认路由"]
```

遇到 `Cannot find device "ppp0"` 时，先查 `eth0` 的链路状态和拨号日志。`ppp0` 由 pppd 创建，无需执行 `ifup ppp0`。

```sh
# 检查 eth0 的链路状态
ip -br link show eth0

# 查看协商速率、双工模式和网线连接状态
ethtool eth0 | grep -E 'Speed|Duplex|Link detected'

# 检查 pppd 是否在运行
pidof pppd

# 查看 ppp0 的地址
ip -br addr show ppp0

# 查看 IPv4 默认路由
ip -4 route show default

# 查看最近 25 条拨号日志
grep -Ei 'pppd|pppoe|PADO|CHAP|PAP' /var/log/messages | tail -n 25
```

IPv4 协商成功后，[wan-up](rootfs-overlay/etc/ppp/wan-up) 将 `ppp0` 设为 `UP`。

```text
eth0    UP       46:4f:84:00:32:b5 <BROADCAST,MULTICAST,UP,LOWER_UP>
ppp0    UP       100.64.92.64 peer 100.64.80.1/32
default dev ppp0 scope link
```

| 现象 | 处理 |
| --- | --- |
| `eth0` 缺少 `UP` 标志 | 核对 [interfaces](rootfs-overlay/etc/network/interfaces) 中的 `auto eth0` 和 `post-up pon wan`，再执行 `ifup eth0` |
| 有 `UP`，缺少 `LOWER_UP` | 若 `Link detected: no`，检查网线和光猫端口 |
| PADO 超时 | 核对光猫桥接端口和运营商要求的 VLAN |
| CHAP 或 PAP 认证失败 | [修改账号或密码并重新拨号](#redial) |
| IP 可达，域名解析失败 | [逐层检查 DNS](#dns) |

<a name="redial"></a>

### 修改账号或密码后重新拨号

[首次配置](README.md#wan)只替换出厂占位符。更改账号或密码时需更新现有记录。

```sh
# 查看当前宽带账号
grep '^user ' /etc/ppp/peers/wan

# 核对 CHAP 和 PAP 认证文件的行数
wc -l /etc/ppp/chap-secrets /etc/ppp/pap-secrets
```

两个认证文件应各有一行。只改密码时，`account` 填原账号。

```sh
# 填写宽带账号和密码
account='宽带账号'
password='宽带密码'

# 同步更新拨号配置和两份认证文件
sed -i "s|^user .*|user \"$account\"|" /etc/ppp/peers/wan
sed -i "1s|.*|\"$account\" * \"$password\" *|" /etc/ppp/chap-secrets /etc/ppp/pap-secrets
```

```sh
# 断开连接，最多等待 15 秒，旧 pppd 退出后再拨号
poff wan || true
for i in $(seq 1 15); do pidof pppd >/dev/null || break; sleep 1; done
if pidof pppd >/dev/null; then
    echo "pppd 尚未退出，请勿重复拨号"
else
    pon wan
fi
```

`pon wan` 在后台拨号。连接建立后，默认路由应指向 `ppp0`，`dig` 应返回 IP 地址。

```sh
# 查看重拨后分配的地址
ip -br addr show ppp0

# 核对 IPv4 和 IPv6 默认路由
ip -4 route show default
ip -6 route show default

# 通过本机 dnsmasq 验证域名解析
dig +short @127.0.0.1 example.com A
```

[wan-pre-up](rootfs-overlay/etc/ppp/wan-pre-up) 允许 `ppp0` 接收路由通告（RA），通过 SLAAC 获取 IPv6 地址。运营商仅提供 DHCPv6-PD 时需另配 PD 客户端。

---

<a name="modes"></a>

## 🔀 切换网络模式

| 模式 | `eth0` | `eth1` | LAN DHCP |
| --- | --- | --- | --- |
| PPPoE（默认） | 拨号，出口 `ppp0` | `192.168.5.1` | R3S |
| DHCP | 向上级获取 IPv4 | `192.168.5.1` | R3S |
| 旁路由（仅 IPv4） | 停用 | `192.168.5.2` | 上级路由器 |

```sh
# 查看网口配置和拨号命令
cat /etc/network/interfaces

# 核对防火墙的接口定义
grep '^define' /etc/nftables.nft

# 查看当前地址和默认路由
ip -br addr
ip route show default
```

记下备份目录。若 SSH 无法连接，可用[读卡器恢复](#rescue)。

```sh
# 备份网口、主机名解析、DHCP 和防火墙配置
save=$(mktemp -d /root/net.XXXXXX)
echo "$save"
cp -p /etc/network/interfaces /etc/hosts /etc/dnsmasq.conf /etc/nftables.nft "$save/"
```

以下命令按默认网段和网口名匹配。执行目标模式对应的命令后，在同一终端[检查并应用](#apply)。若已启用 [Mihomo](#proxy)，还需同步调整 LAN 地址和 IPv6 设置。

### PPPoE 主路由 → DHCP 主路由

`eth0` 接上级路由器的 LAN 口。上级网段不能与 `192.168.5.0/24` 重叠。从旁路由切换时，先[恢复 PPPoE 配置](#to-ppp)，中间无需重启。

```sh
# 停用 PPPoE，改用 DHCP 获取 IPv4 地址并接收 IPv6 路由通告
sed -i '
  /^    post-up pon wan$/s/^/#/
  /^    pre-down poff wan/s/^/#/
  s/^iface eth0 inet manual$/iface eth0 inet dhcp/
  s/eth0\.accept_ra=0/eth0.accept_ra=2/
' /etc/network/interfaces

# 将防火墙的 WAN 接口改为 eth0
sed -i 's/^define WAN_IF = .*/define WAN_IF = "eth0"/' /etc/nftables.nft
```

重启后用 `ip -br addr show eth0` 核对 DHCP 分配的 IPv4 地址和通过 RA 获取的 IPv6 地址。本机 DNS 仍为 `127.0.0.1`。

### 主路由 → 单口旁路由

上级网关 `gateway` 和旁路由地址 `r3s_ip` 应在同一 `/24` 网段。`r3s_ip` 要避开上级 DHCP 地址池。

若上级网关也是 `192.168.5.1`，先用电脑直连 `eth1`，避免地址冲突。重启后将 `eth1` 接上级 LAN，`eth0` 留空。

```sh
# 设置上级网关和旁路由地址
gateway='192.168.5.1'
r3s_ip='192.168.5.2'

# 停用 eth0，为 eth1 设置 IPv4 地址和默认网关
sed -i "
  s/^auto eth0$/#&/
  s/eth1\.accept_ra=0/eth1.disable_ipv6=1/
  s|192\.168\.5\.1/24|$r3s_ip/24|
  s|address fd00:2000:1108:5::1/64|gateway $gateway|
" /etc/network/interfaces

# 更新本机主机名对应的地址
sed -i "s/^192\.168\.5\.1 /$r3s_ip /" /etc/hosts

# 停用 DHCP 和 RA，过滤 AAAA 记录
sed -i 's/^dhcp-/#off &/;s/^enable-ra$/filter-AAAA/' /etc/dnsmasq.conf

# 通过 eth1 转发 IPv4 流量
sed -i 's/^define IPV4_OUT = .*/define IPV4_OUT = $LAN_IF/' \
    /etc/nftables.nft
```

切换后 R3S 停止 DHCP 和 RA，dnsmasq 过滤 AAAA 记录。客户端将网关和 DNS 设为 `r3s_ip`，并关闭 IPv6，避免流量绕过旁路由。

<a name="to-ppp"></a>

### DHCP 主路由 / 旁路由 → PPPoE 主路由

从旁路由切回时，电脑直连 `eth1`，临时使用同网段的空闲地址（如 `192.168.5.3/24`），`r3s_ip` 填旁路由地址。从 DHCP 切回时保留示例值。

切回后 LAN 恢复为 `192.168.5.1`，拨号凭据不变。若从未填写宽带账号，按[首次配置](README.md#wan)写入账号和密码，完成下方校验后再重启。

```sh
# 填写旁路由当前的管理地址
r3s_ip='192.168.5.2'

# 恢复 eth0 拨号和 eth1 的双栈地址
sed -Ei "
  s/^#auto eth0$/auto eth0/
  /^#    post-up pon wan$/s/^#//
  /^#    pre-down poff wan/s/^#//
  s/^iface eth0 inet dhcp$/iface eth0 inet manual/
  s/eth0\.accept_ra=2/eth0.accept_ra=0/
  s/eth1\.disable_ipv6=1/eth1.accept_ra=0/
  s|address $r3s_ip/24$|address 192.168.5.1/24|
  s|^    gateway [0-9.]+$|    address fd00:2000:1108:5::1/64|
" /etc/network/interfaces

# 恢复主机名对应的 LAN 地址
sed -i "s/^$r3s_ip /192.168.5.1 /" /etc/hosts

# 恢复 DHCP、RA 和 AAAA 解析
sed -i 's/^#off //;s/^filter-AAAA$/enable-ra/' /etc/dnsmasq.conf

# 恢复 ppp0 作为外网出口
sed -i '
  s/^define WAN_IF = .*/define WAN_IF = "ppp0"/
  s/^define IPV4_OUT = .*/define IPV4_OUT = $WAN_IF/
' /etc/nftables.nft
```

<a name="apply"></a>

### 检查并应用

```sh
# 与备份逐项比对，确认 sed 匹配了目标配置
diff -u "$save/interfaces" /etc/network/interfaces
diff -u "$save/hosts" /etc/hosts
diff -u "$save/dnsmasq.conf" /etc/dnsmasq.conf
diff -u "$save/nftables.nft" /etc/nftables.nft

# 检查 dnsmasq 和 nftables 配置语法
dnsmasq --test
nft -c -f /etc/nftables.nft
```

校验通过后执行 `reboot`，重连后用 `ip -4 route show default` 核对默认路由。PPPoE 走 `ppp0`，DHCP 走 `eth0`，旁路由经 `eth1` 指向上级网关。

### 恢复原模式

若原管理地址与上级网关冲突，先断开上级网线。`save` 填切换前的备份目录。

```sh
# 从指定目录还原网络配置，校验通过后重启
save='/root/net.XXXXXX'
cp -p "$save/interfaces" /etc/network/interfaces &&
cp -p "$save/hosts" "$save/dnsmasq.conf" "$save/nftables.nft" /etc/ &&
dnsmasq --test && nft -c -f /etc/nftables.nft && reboot
```

### 修改主路由 LAN 网段

新网段不能与 WAN 重叠。以下示例将 `192.168.5.0/24` 改为 `192.168.8.0/24`。

```sh
# 查找仍在使用原网段的配置
grep -nF '192.168.5.' /etc/network/interfaces /etc/hosts /etc/dnsmasq.conf /etc/chrony/chrony.conf
```

```sh
# 替换网段，原文件保留为 .bak
lan='192.168.8'
sed -i.bak "s/192\.168\.5\./$lan./g" \
    /etc/network/interfaces /etc/hosts /etc/dnsmasq.conf /etc/chrony/chrony.conf

# 检查修改后的 dnsmasq 配置
dnsmasq --test
```

网关、DNS 和 NTP 改为 `192.168.8.1`，地址池改为 `192.168.8.10` 至 `192.168.8.200`。重启前同步更新自定义租约和 [Mihomo](#proxy) 中引用旧网段的配置。电脑重新获取租约后用新地址登录。

<details>
<summary>交换 WAN 和 LAN</summary>

同步调整 `/etc/network/interfaces`、`/etc/ppp/peers/wan`、`/etc/dnsmasq.conf` 和 `/etc/nftables.nft` 中的网口名。DHCP 上网时，把 `/etc/udhcpc/udhcpc.conf` 的 `NO_DNS` 改为新 WAN 口。

</details>

---

<a name="dns"></a>

## 🔍 DNS 与 DHCP

```mermaid
flowchart LR
    D["dnsmasq :53"] --> S["SmartDNS :6053"]
    S -->|DoH| H["AliDNS / DNSPod"]
    D -. 可选 .-> M["Mihomo :1053"]
```

[SmartDNS](rootfs-overlay/etc/smartdns/smartdns.conf) 直连 DoH 上游 IP。修改上游后执行 `rc-service smartdns restart`。

### 排查 DNS 解析失败

```sh
# 查看 dnsmasq 当前使用的上游
grep '^server=' /etc/dnsmasq.conf

# 直接查询 SmartDNS（6053）
dig +short @127.0.0.1 -p 6053 example.com

# 通过 dnsmasq（53）查询同一域名
dig +short @127.0.0.1 example.com
```

- `6053` 查询失败时，检查默认路由和 `/var/log/messages`。若 TLS 证书校验失败，用 `date` 核对系统时间，并检查 [chrony](rootfs-overlay/etc/chrony/chrony.conf) 的同步状态。
- `6053` 正常但 `53` 查询失败时，核对 `server=`。若指向 `6053`，检查 `rc-service dnsmasq status`。若指向 `1053`，则[直接查询 Mihomo](#mihomo-dns)。

### DHCP 固定租约与内网域名解析

两项可以单独配置，按需写入 `/etc/dnsmasq.d/lan.conf`。

**DHCP 固定租约**

R3S 作主路由时，按 MAC 地址为 NAS 分配固定 IP。作旁路由时，固定租约设在上级路由器上。

```ini
# MAC 地址、固定 IP、主机名、租期（infinite 表示永久）
dhcp-host=02:00:00:00:00:09,192.168.5.9,nas,infinite
```

**内网域名解析**

客户端使用 R3S 作为 DNS 时，以下规则生效。若 NAS 已手动设置静态 IP，只需配置这一项。

```ini
# 将 nas.example.com 及其子域名解析到 NAS 的 IPv4 地址
address=/nas.example.com/192.168.5.9

# 仅在本地处理这些域名的查询，避免将 AAAA 等请求转发到上游
local=/nas.example.com/
```

```sh
# 校验配置并重启 dnsmasq
dnsmasq --test && rc-service dnsmasq restart
```

修改固定租约后，客户端需重新获取 DHCP 租约。

---

<a name="firewall"></a>

## 🛡️ 防火墙

[nftables](rootfs-overlay/etc/nftables.nft) 默认丢弃未匹配的入站和转发流量。

- 允许 `eth1` 和 Mihomo TUN 入站，允许 LAN 访问外网和 Docker 容器。
- 防火墙预留了 Docker 网桥的转发规则，默认禁止公网主动连接容器。
- WAN 进出方向均启用 TCP MSS 钳制。IPv4 出口启用 NAT，NAT66 仅匹配 `fd00:2000:1108:5::/64`。

```sh
# 查看当前生效的防火墙规则
nft list ruleset

# 检查 IPv4 和 IPv6 转发开关，两项均应为 1
sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding
```

自定义规则放在 `/etc/nftables.d/*.nft`，随主配置一起加载。

```sh
# 校验通过后重新加载防火墙规则
nft -c -f /etc/nftables.nft && nft -f /etc/nftables.nft
```

---

<a name="proxy"></a>

## 🚀 Mihomo TUN 与 DNS 配置

### 1. 配置 `/etc/mihomo/config.yaml`

固件已安装 Mihomo，默认未启用。首次使用时，将包含节点和规则的配置文件放到 `/etc/mihomo/config.yaml`。

重装固件后 UID 可能变化，因此 `tun.exclude-uid` 以本机查询结果为准。

```sh
# 查询 tun.exclude-uid 需要填写的两个 UID
id -u smartdns
id -u nezha
```

以下配置使用 [TUN](https://wiki.metacubex.one/config/inbound/tun/) 和 [Fake-IP](https://wiki.metacubex.one/config/dns/#enhanced-mode)。若自定义 `tun.device`，名称需匹配[防火墙](rootfs-overlay/etc/nftables.nft)中的 `TUN_IF`。

| 配置项 | 取值 |
| --- | --- |
| `tun.enable`、`tun.auto-route`、`dns.enable` | `true` |
| [`tun.auto-redirect`](https://wiki.metacubex.one/config/inbound/tun/#auto-redirect) | `true`，使用 Docker 时需添加[防火墙规则](#docker-firewall) |
| `dns.enhanced-mode` | `fake-ip` |
| `dns.listen` | `127.0.0.1:1053` |
| `dns.fake-ip-range6` | `2001:2::/48` |
| [`tun.exclude-uid`](https://wiki.metacubex.one/config/inbound/tun/#exclude-uid) | 上述两个 UID |

为避免 TUN 劫持发往 dnsmasq 的查询，将 LAN 地址加入 [`tun.route-exclude-address`](https://wiki.metacubex.one/config/inbound/tun/#route-exclude-address)，保留已有排除项。

| 模式 | `tun.route-exclude-address` | `ipv6` / `dns.ipv6` |
| --- | --- | --- |
| PPPoE / DHCP 主路由 | `192.168.5.1/32`、`fd00:2000:1108:5::1/128` | `true` |
| 单口旁路由 | `192.168.5.2/32` | `false` |

若 LAN 网段有改动，按实际地址调整 `tun.route-exclude-address`、`bind-address`、`external-controller` 和 `lan-allowed-ips`。

### 2. 启动 Mihomo

dnsmasq 切到 Mihomo 后，若 Mihomo 未设为开机启动，重启后将无法解析域名。

```sh
# 校验配置，设置开机启动并立即启动 Mihomo
mihomo -t -d /etc/mihomo && rc-update add mihomo default && rc-service mihomo start
```

服务已运行时用 `mihomo -t -d /etc/mihomo && rc-service mihomo reload`。修改 `external-ui*` 后需用 `restart`。

<a name="mihomo-dns"></a>

### 3. 将 dnsmasq 的上游改为 Mihomo（`1053`）

```sh
# 直接查询 Mihomo，检查是否返回 Fake-IP
dig +short @127.0.0.1 -p 1053 example.com
```

仅在 `1053` 返回 Fake-IP（`198.18.x.x`）后切换。切换后 `53` 也应返回 Fake-IP。

```sh
# 切换到 Mihomo，重启 dnsmasq 后验证解析结果
sed -i '/^server=/s/#6053$/#1053/' /etc/dnsmasq.conf &&
dnsmasq --test && rc-service dnsmasq restart &&
dig +short @127.0.0.1 example.com
```

### 4. 切回 SmartDNS（`6053`）并停用 Mihomo

```sh
# 直接查询 SmartDNS，检查是否返回真实 IP
dig +short @127.0.0.1 -p 6053 example.com
```

确认 SmartDNS 返回真实 IP 后再切回。

```sh
# 切回 SmartDNS，重启 dnsmasq 后验证解析结果
sed -i '/^server=/s/#1053$/#6053/' /etc/dnsmasq.conf &&
dnsmasq --test && rc-service dnsmasq restart &&
dig +short @127.0.0.1 example.com
```

仅当 dnsmasq 也返回真实 IP 时，才停用 Mihomo。

```sh
# 停止 Mihomo 并取消开机启动
rc-service mihomo stop && rc-update del mihomo default
```

---

<a name="docker"></a>

## 🐳 Docker 与 Compose

### 1. 安装 Docker 和 Compose

```sh
# 检查安装状态、可用空间和防火墙服务
apk info -e docker docker-cli-compose
df -h /
rc-service nftables status
```

```sh
# 从 Alpine 软件仓库安装 Docker 和 Compose 插件
apk update && apk add docker docker-cli-compose
```

### 2. 保留路由器的转发策略

首次启动前设置 [`ip-forward-no-drop`](https://docs.docker.com/engine/network/packet-filtering-firewalls/)，避免 Docker 将默认转发策略改为 `DROP`。Docker 仍管理容器网络和端口映射。

```sh
# 将选项合并到现有配置，首次安装时创建配置文件
conf=/etc/docker/daemon.json
mkdir -p /etc/docker
if [ -f "$conf" ]; then
    jq '."ip-forward-no-drop" = true' "$conf" > "$conf.new"
else
    echo '{"ip-forward-no-drop": true}' > "$conf.new"
fi &&
dockerd --validate --config-file "$conf.new" &&
mv "$conf.new" "$conf"
```

<a name="docker-firewall"></a>

### 3. 配置 Mihomo 与 Docker 的防火墙规则

不使用 Mihomo 或保持 `auto-redirect: false` 时，直接跳到第 4 步。

```sh
# 检查 TUN 配置和固件预留的 Docker 网桥规则
grep -E '^  (auto-route|auto-redirect):' /etc/mihomo/config.yaml
grep -E '^define DOCKER_IF|^include ' /etc/nftables.nft
```

开启 `auto-redirect` 后，Mihomo 会把容器的 TCP 连接重定向到本机，随后被 `input` 链拦截。以下规则保留原目标地址，让容器流量按路由表转发，无需向容器开放宿主机端口。

```sh
# 在 Mihomo 重定向前处理 Docker 网桥发往非本机地址的 TCP 连接
mkdir -p /etc/nftables.d
cat > /etc/nftables.d/docker-mihomo.nft <<'EOF'
add chain inet nat docker_tcp { type nat hook prerouting priority dstnat - 1; policy accept; }
add rule inet nat docker_tcp iifname $DOCKER_IF meta l4proto tcp fib daddr type != local counter dnat ip to ip daddr
add rule inet nat docker_tcp iifname $DOCKER_IF meta l4proto tcp fib daddr type != local counter dnat ip6 to ip6 daddr
EOF

# 校验并加载主配置，保留 Docker 和 Mihomo 各自的表
nft -c -f /etc/nftables.nft && nft -f /etc/nftables.nft
nft list chain inet nat docker_tcp
```

如果 `auto-route` 已开启、`auto-redirect` 仍为 `false`，加载规则后再开启重定向。两项均为 `true` 时跳过此段。

```sh
# 备份并修改现有 TUN 配置，校验通过后重启 Mihomo
conf=/etc/mihomo/config.yaml
sed -i.bak 's/^  auto-redirect: false$/  auto-redirect: true/' "$conf" &&
mihomo -t -d /etc/mihomo && rc-service mihomo restart
```

### 4. 启动与验证

```sh
# 设置开机启动并启动 Docker
rc-update add docker default && rc-service docker start
```

```sh
# 检查服务、引擎和 Compose 版本
rc-service docker status
docker version
docker compose version

# 检查 IPv4 和 IPv6 转发策略，首行均应为 -P FORWARD ACCEPT
iptables -S FORWARD | head -1
ip6tables -S FORWARD | head -1

# 验证容器域名解析和 HTTPS 访问，退出后自动删除容器
docker run --rm alpine:3.22 sh -c 'nslookup example.com && wget -T 8 -O /dev/null https://example.com'
```

---

<a name="agent"></a>

## 📡 Nezha Agent

固件已安装 Agent，默认未启用。将[面板生成的配置](https://nezha.wiki/guide/agent.html)保存到 `/etc/nezha-agent/config.yml`。服务以 `nezha` 用户运行，仅授予 `cap_net_raw`。

```sh
# 允许 nezha 组读取配置文件
chown root:nezha /etc/nezha-agent/config.yml
chmod 640 /etc/nezha-agent/config.yml

# 设置开机启动并立即启动 Agent
rc-update add nezha-agent default
rc-service nezha-agent start

# 查看 Agent 运行状态
rc-service nezha-agent status
```

- 修改配置后执行 `rc-service nezha-agent restart`。
- 停用时执行 `rc-service nezha-agent stop`，再用 `rc-update del nezha-agent default` 取消自启。

### Agent 已启动但未上线

按上面的 [Mihomo 配置](#proxy)，`nezha` 的流量会绕过 TUN。因此，面板域名解析为 Fake-IP（`198.18.x.x` 或 `2001:2::x`）时，Agent 无法连接面板。

将面板域名和 TCPing 目标域名加入 [`dns.fake-ip-filter`](https://wiki.metacubex.one/config/dns/#fake-ip-filter)。若通过转发机连接面板，可在 `/etc/nezha-agent/hosts`（`root:nezha`，`0644`）中指定转发机 IP。

```text
127.0.0.1   localhost.localdomain localhost
::1         localhost localhost.localdomain
<转发机IP>  <面板域名>
```

重启 Agent 后，这份只读的 `/etc/hosts` 仅对 Agent 生效。SNI 和证书校验仍使用面板域名。

---

<a name="upgrade"></a>

## 🔄 内核升级与回退

```sh
# 查看正在运行的内核版本
uname -r

# 查看根分区剩余空间
df -h /

# 核对启动项和已安装的内核文件
cat /boot/extlinux/extlinux.conf
ls -lh /boot
```

```sh
# 确认根分区空间充足后，下载并安装最新内核
upgrade-kernel
```

出现 `Reboot to load` 后执行 `reboot`，重新登录后用 `uname -r` 核对版本并[验证联网](README.md#online)。

| 命令 | 用途 |
| --- | --- |
| `upgrade-kernel --force` | 重装同版本 |
| `upgrade-kernel --allow-downgrade` | 允许降级 |
| `R3S_REPO=owner/repo upgrade-kernel` | 临时切换仓库 |
| `R3S_GITHUB_PROXY=https://mirror upgrade-kernel` | 为附件 URL 加前缀 |

升级时保留当前运行的内核，重装同一版本时保留原有的备用启动项。若升级后无法启动，可用[读卡器切回旧内核](#rescue)。

---

<a name="rescue"></a>

## 💾 用读卡器恢复系统

### 挂载根分区

R3S 断电后取出 microSD 卡，用读卡器接入电脑。若 Windows 提示格式化，选择「取消」。从 Ubuntu 启动 U 盘进入「试用 Ubuntu」，打开终端。

```sh
# 按容量、卷标和文件系统识别 microSD 卡
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS
```

按容量和卷标找到 `alpine-root`（ext4）。若已自动挂载，将 `card` 设为实际挂载目录，跳过下一段。否则 `part` 填分区路径，如 `/dev/sdb1`。

```sh
# 指定根分区和挂载目录
part='/dev/sdX1'
card='/mnt/r3s'

# 将卡上的根分区挂载到电脑
sudo mkdir -p "$card"
sudo mount "$part" "$card"
```

```sh
# 确认挂载的是目标分区
findmnt --mountpoint "$card"

# 核对卡上的主机名和启动配置
cat "$card/etc/hostname"
cat "$card/boot/extlinux/extlinux.conf"
```

### 网络配置错误，SSH 无法连接

```sh
# 查看卡上配置的 LAN 地址
cat "$card/etc/network/interfaces"

# 按修改时间列出网络配置备份
sudo ls -ldt "$card"/root/net.*
```

若要恢复切换前的网络模式，`save` 填卡上的备份目录。

```sh
# 检查备份中的 LAN 地址和网口配置
save="$card/root/net.XXXXXX"
sudo cat "$save/interfaces"
```

```sh
# 确认备份对应原网络模式后，还原四个配置文件
mountpoint -q "$card" &&
sudo cp -p "$save/interfaces" "$card/etc/network/interfaces" &&
sudo cp -p "$save/hosts" "$save/dnsmasq.conf" "$save/nftables.nft" "$card/etc/"
```

若只改过 LAN 网段，用各自的 `.bak` 文件恢复 `interfaces`、`hosts`、`dnsmasq.conf` 和 `chrony.conf`。没有备份时，先将卡内的 `etc` 目录另存到电脑。

### 内核升级后无法启动

```sh
# 查看备用启动项引用的内核和设备树
conf="$card/boot/extlinux/extlinux.conf"
grep -A 3 '^label alpine-prev$' "$conf"

# 核对卡上的内核和设备树文件
ls -lh "$card"/boot/Image-* "$card"/boot/dtbs-*/rockchip/rk3566-nanopi-r3s.dtb
```

确认 `alpine-prev` 的 `kernel` 和 `fdt` 在卡内都存在后再回退。若只有 `alpine`，保留原卡，改用备用卡写入已知可用的固件。

```sh
# 备份启动配置并将 alpine-prev 设为默认启动项
mountpoint -q "$card" &&
grep -qx 'label alpine-prev' "$conf" &&
sudo sed -i.bak 's/^default alpine$/default alpine-prev/' "$conf"

# 确认默认启动项已改为 alpine-prev
grep '^default ' "$conf"
```

### 卸载与验证

```sh
# 将缓存写入卡中并卸载分区
sync
sudo umount "$card"
```

卸载后插卡开机，用恢复后的 LAN 地址登录。若回退了内核，用 `uname -r` 核对版本，再[验证联网](README.md#online)。

---

<a name="build"></a>

## 🔨 硬件与启动

[网口绑定脚本](rootfs-overlay/usr/local/sbin/pin-netnames) 根据 `fe010000.ethernet` 和 PCI ID `10ec:8168` 区分 WAN、LAN。用 `ip -br link` 查看 MAC 地址，用 `readlink -f /sys/class/net/eth0/device` 核对 `eth0` 的设备路径。

U-Boot 根据 SoC 芯片 ID 派生两个 MAC 地址。[板级设备树](kernel/rk3566-nanopi-r3s.dtsi) 将 PCIe 网卡映射到 `ethernet1`，以便 U-Boot 传递第二个地址。

GMAC 的 PHY 由 RK809 的 SWOUT1 供电，收发延时由 RTL8211F 提供。过热保护通过 GPIO0_A1 拉低 RESETn，温度阈值沿用主线配置。

[interfaces](rootfs-overlay/etc/network/interfaces) 在 `lo` 启用后将其运行状态设为 `UP`。`cat /proc/cmdline` 中的 `dummy.numdummies=0 ifb.numifbs=0` 禁止开机时预建 dummy 和 IFB 设备。

### 系统启动与磁盘分区

U-Boot 和内核通过 UART2 输出启动日志，Alpine 不提供串口登录。

系统按 PARTUUID 挂载单个 ext4 根分区，无 initramfs。[首次启动](rootfs-overlay/usr/local/sbin/grow-root) 自动将备份 GPT 移至卡尾，再扩展分区和文件系统。

| 位置 | 内容 |
| --- | --- |
| 扇区 0 – 33 | 保护 MBR 和主 GPT |
| 32 KiB | U-Boot、TPL、SPL 和 BL31 |
| 16 MiB | `alpine-root` |
| 镜像末尾 2 MiB | 备份 GPT 预留空间 |

### 目录结构

| 路径 | 用途 |
| --- | --- |
| [`.github/workflows/build.yml`](.github/workflows/build.yml) | CI 自动构建与 Release 发布（每天 04:00 SGT 检查上游） |
| [`kernel/`](kernel/) | 内核配置片段与板级设备树 |
| [`rootfs-overlay/`](rootfs-overlay/) | 预置配置、OpenRC 服务与运维脚本 |
| [`scripts/`](scripts/) | 版本检查、引导/内核编译、根文件系统构建与镜像打包 |
