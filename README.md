# NanoPi R3S Alpine Router

编译 NanoPi R3S（RK3566，MicroSD 卡启动）使用的 Alpine Linux 主路由镜像。引导和内核都跟主线走，在 GitHub Actions 的 `ubuntu-24.04-arm` 原生 ARM64 环境里从源码构建。

> [!TIP]
> 刷卡、上机检查、切换 PPPoE、CAKE 限速、Mihomo / Nezha 配置、端口转发和串口排错命令见 **[OPS.md](OPS.md)**。

## 🗺️ 网络与 DNS 结构

```mermaid
flowchart LR
    ISP(["上游宽带"]) <-->|"eth0 / ppp0 (板载 GMAC)"| FW["nftables · BBR · CAKE"]
    FW <-->|"eth1 · 192.168.5.1/24 (PCIe Realtek)"| LAN(["内网设备"])

    LAN -.->|"53"| DNSMASQ["dnsmasq"]
    DNSMASQ -.->|"127.0.0.1:6053"| SMARTDNS["SmartDNS"]
    SMARTDNS -.->|"DoH · TCP 443"| DOH(["阿里云 / 腾讯 DNSPod"])
```

## 📋 默认配置

| 项目 | 默认值 |
| :--- | :--- |
| WAN (`eth0`) | DHCP；预置 `/etc/ppp/peers/wan`（`mtu/mru 1492` + LCP 保活重拨），可切 PPPoE |
| LAN (`eth1`) | `192.168.5.1/24` + `fd00:2000:1108:5::1/64`（DHCP `.10–.200`，租期 `12h`，无状态 IPv6 RA） |
| DNS 链路 | `dnsmasq (:53)` → `smartdns (:6053)`，转发配置在 `/etc/dnsmasq.d/10-upstream.conf` |
| SSH | `root@192.168.5.1:22`，初始密码 `admin`，允许密钥与密码登录，默认 Shell 为 `/bin/bash` |
| 串口 | `ttyS2`（3-pin Debug UART2），`1500000 8N1` |
| 时区 / NTP | `Asia/Singapore`；`ntp.aliyun.com`、`ntp.tencent.com`、`ntp.ntsc.ac.cn`（同步写入板载 RTC） |
| APK 软件源 | 构建时走官方 `dl-cdn.alpinelinux.org`，封包前切为 `https://mirrors.cernet.edu.cn/alpine/` |
| 默认自启 (`default`) | `chronyd`、`smartdns`、`dnsmasq`、`sshd` |
| 预装不自启 | `mihomo`、`nezha-agent`、`sqm-cake` |
| 预装常用工具 | `vim`、`tmux`、`fastfetch`、`htop`、`nexttrace`、`tcping`、`mtr`、`iftop`、`iperf3`、`tcpdump`、`nmap`、`dig`、`conntrack` |

## 💾 启动、分区与存储

SD 卡不拆 `boot` 分区，也不带 initramfs。Rockchip SDMMC 和 `ext4` 驱动直接编进内核，靠固定 `PARTUUID`（`52335300-0000-4000-8000-000000000001`）由 `extlinux.conf` 挂载根分区，避开不同内核下 SD 卡与 eMMC 的 `mmcblk0` / `mmcblk1` 编号互换问题。

| 扇区（512B） | 位置 | 内容 | 备注 |
| :--- | :--- | :--- | :--- |
| `0` | `0` | Protective MBR | GPT 保护扇区 |
| `1` – `33` | `512 B` – `16.5 KiB` | 主 GPT 分区表 | `first-lba: 34` |
| `64` 起 | `32 KiB` 起 | `u-boot-rockchip.bin` | TPL (`1056MHz` DDR) + SPL + ATF `BL31` + U-Boot |
| `32768` 起 | `16 MiB` 起 | `alpine-root` (`ext4`) | ARM64 Root GUID `B921B045-1DF0-41C3-AF44-4C6F280D3FAE`，带 `LegacyBIOSBootable` |
| 末尾 `4096` 扇区 | 尾部 `2 MiB` | 备份 GPT 余量 | 首次启动由 `sgdisk -e` 移到卡尾 |

第一次通电时，`boot` 阶段的 `grow-root` 会确认根分区在磁盘末尾，然后把备份 GPT 移到卡尾、在线扩分区并跑 `resize2fs`，最后写下 `/var/lib/grow-root.done` 并把自己移出 `boot` 启动项。

为了少磨 SD 卡，根分区挂载带了 `noatime,nodiratime,commit=60`，`/tmp` 用 `tmpfs`（上限 25% 内存）。`/var/log` 仍落在卡上方便查问题，但 `syslogd` 设了 `-s 1024 -b 5`，单文件满 1 MiB 自动轮转，最多留 5 份。

内核升级通过内置的 `/usr/local/sbin/upgrade-kernel` 完成：拉取最新独立内核包并校验 `.sha256`，先写好 `/boot/Image-<ver>`、`/boot/dtbs-<ver>` 和 `/lib/modules/<ver>-r3s`，再原子替换 `extlinux.conf`，同时把当前正在跑的内核留作 `alpine-prev` 回退项，并顺手清掉更早的旧版本。默认不许降级，升级完也不自动重启。

## 🌐 硬件、网络与服务

### 网卡与板载外设

DDR TPL 和 ATF `BL31` 在编译时从 `rockchip-linux/rkbin` 取最新版。内核内建了板载 GMAC + RTL8211F PHY（`stmmac` / `dwmac-rockchip`）、PCIe Gen2 RTL8111H（`r8169` + `linux-firmware-rtl_nic`，开启 `CONFIG_FW_LOADER_COMPRESS_ZSTD=y` 直接读取 `.zst` 固件）、板载 `HYM8563` RTC 以及 GPIO `netdev` 网卡灯触发器。

双网口即使驱动都内建，探测顺序偶尔也会抖动。`pin-netnames` 放在 `mdev` 之后、`nftables` 和 `networking` 之前运行，按总线路径把板载 GMAC（`fe010000.ethernet`）绑成 `eth0`（WAN），把 PCIe Realtek（`0x10ec` / `r8169`）绑成 `eth1`（LAN）。如果刚好反了会借 `r3s_tmp*` 过渡改名；一旦识别超时或改名后复核失败，直接报错停掉后续网络和防火墙，防止把未知网口当成内网口放行。

### DNS 与冷启动对时

`smartdns` 和 `dnsmasq` 默认自启，顺序由 `before dnsmasq` 与 `/etc/conf.d/dnsmasq` 里的 `rc_after="smartdns"` 固定。本机 `/etc/resolv.conf` 锁在 `127.0.0.1`，并通过 `/etc/udhcpc/udhcpc.conf` 禁止 WAN 口 DHCP 改写。`dnsmasq` 只监听 `eth1`（`bind-dynamic`），开了 `stop-dns-rebind`（保留 `rebind-localhost-ok`）、`domain-needed` 和 `bogus-priv`。

SmartDNS 用 UDP 解析 DoH 上游自身的域名，常规查询走阿里云和腾讯 DNSPod 的 DoH。TLS 证书校验依赖系统时间，当前 chrony 使用域名，冷启动时由板载 RTC 提供初始时间。

### 防火墙、内核参数与队列

- **`nftables`**：`input` / `forward` 默认 `drop`。放行 `LAN_IF` 与 `TUN_IF`（`genshin` / `Meta` / `mihomo` / `tun*` / `utun*`），WAN 侧必要 ICMP / ICMPv6 限速 `10/second`。为了兼容 Mihomo TUN，去掉了 `flowtable` 流卸载；`WAN_IF` 同时匹配 `{ "eth0", "ppp0" }`（PPPoE 模板在构建期自动匹配 `pppoe.so` 或 `rp-pppoe.so`），带 TCP MSS 钳制和 `fd00::/8` NAT66。规则文件开头只删建 `filter` 和 `nat` 两张表，用 `nft -f` 重载时不会冲掉 Mihomo 自己的表，末尾自动加载 `/etc/nftables.d/*.nft`。
- **`sysctl`**：默认开 `BBR + fq`、双栈转发、`accept_ra=2`（开转发后仍接收运营商 RA）、`rp_filter=0`（兼容 TUN / TPROXY 策略路由）、`nf_conntrack_max=102400`、16 MiB 套接字缓冲，调高了 ARP/NDP 邻居表上限，并打开 `tcp_syncookies`、`kptr_restrict=2`、`dmesg_restrict=1` 与硬/软链接保护，关掉 ICMP 重定向和源路由。
- **CAKE SQM**：默认限速为 `0`（不启用）。开启后上行直接挂 WAN 口（`diffserv4`、`dual-srchost`、`nat`、`ack-filter`），下行经 `ifb4<wan>` 重定向（`besteffort`、`dual-dsthost`、`nat`、`wash`、`ingress`），不影响内网互访速度；PPPoE 重拨由 `/etc/ppp/ip-up.d/90-sqm-cake` 自动重挂。
- **代理与容器支持**：内核已打开 `TUN`、`NFT_REDIR`、`NFT_TPROXY`、`NFT_SOCKET`，同时编入了 Docker 需要的 `overlayfs`、`veth`、`bridge_netfilter`、完整 `cgroups` / `namespaces` 和 `iptables-nft` 兼容层（不依赖老的 legacy `ip_tables`）。
- **服务守护**：`smartdns` 和 `nezha-agent` 都用各自的 `nologin` 账号跑，只给 `cap_net_raw`，由 OpenRC `supervise-daemon` 守护；`mihomo` 设了 `ulimit -n 1048576`，支持 `rc-service mihomo reload`（`SIGHUP` 热重载）。

> [!IMPORTANT]
> `smartdns` 和 `nezha` 的 UID / GID 是在构建镜像时动态分配的。写 Mihomo 的 `tun.exclude-uid` 前，先在机器上跑 `id -u` 看实际数值（见 [OPS.md](OPS.md)）。

## 🤖 自动构建

GitHub Actions 每天新加坡时间 `04:00` 跑一次版本检查，发现当前 Alpine + Linux 版本组合已经发过完整 Release 就直接跳过；手动点 `Run workflow` 则始终按当前最新版构建，同版本组合重复构建会覆盖更新对应 Release 的附件。

| 发布信息 | 内容 |
| --- | --- |
| Release 标题 | `NanoPi R3S · Alpine <Alpine 版本> · Linux <内核版本>` |
| Tag | `r3s-alpine-<Alpine 版本>-linux-<内核版本>` |
| 发布产物 | **完整镜像**：`nanopi-r3s-<Alpine 版本>-<内核版本>.img.xz`（附同名 `.sha256` 校验文件）<br>**独立内核**：`nanopi-r3s-linux-<内核版本>.tar.xz`（附同名 `.sha256` 校验文件） |

| 组件 | 版本策略 | 说明 |
| :--- | :--- | :--- |
| Linux 内核 | 跟 `latest_stable` | 取 `kernel.org` 最新稳定版，编译前检查 `kernel/r3s-router.fragment` 里所有 `=y` 项均已生效 |
| Alpine Linux | 跟 `latest-stable` | 拉官方最新稳定版 `aarch64` `minirootfs` |
| U-Boot | 固定 `v2026.10` | 版本由 `scripts/build-boot.sh` 指定。U-Boot 负责初始化 RK3566 并读取 `extlinux.conf` |

## 🗂️ 目录结构

```text
.
├── .github/workflows/build.yml   # Actions 构建与发布工作流
├── scripts/
│   ├── resolve-versions.sh       # 查上游版本，决定本次是否需要构建
│   ├── build-boot.sh             # 编译 U-Boot、内核，打独立内核包
│   ├── install-rootfs.sh         # 解包 Alpine、装包、放附加二进制、建系统账号
│   ├── configure-rootfs.sh       # 合入内核与 overlay、写引导配置与服务链接
│   └── pack-image.sh             # 生成 ext4，拼装 GPT 整盘镜像
├── kernel/r3s-router.fragment    # 叠加在 arm64 defconfig 上的内核配置片段
├── rootfs-overlay/               # 拷进根文件系统的配置文件与服务脚本
├── README.md
└── OPS.md
```
