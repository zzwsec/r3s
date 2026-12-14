# NanoPi R3S · Alpine Linux

[![构建状态](https://github.com/zzwsec/r3s/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/zzwsec/r3s/actions/workflows/build.yml)

[下载固件](https://github.com/zzwsec/r3s/releases/latest) · [备忘录](OPS.md)

RK3566，主线 U-Boot 和 Linux，microSD 启动。默认 PPPoE，可[切换为 DHCP 主路由或单口 IPv4 旁路由](OPS.md#切换模式)。Mihomo、Nezha Agent 和 CAKE SQM 按需启用。

## 🔌 接线与登录

| 项目 | 默认配置 |
| --- | --- |
| WAN · `eth0` | 板载 GMAC 接光猫，PPPoE 拨号，`ppp0` MTU 1492 |
| LAN · `eth1` | PCIe Realtek，`192.168.5.1/24` · `fd00:2000:1108:5::1/64` |
| DHCP | `192.168.5.10` – `192.168.5.200`，租期 12 小时，IPv6 SLAAC |
| SSH | `ssh root@192.168.5.1`，初始密码 `admin` |
| 串口 | UART2 · `1500000 8N1` |

[网口绑定](rootfs-overlay/usr/local/sbin/pin-netnames) 按 `fe010000.ethernet` 和 PCI ID `10ec:8168` 区分 WAN、LAN。

主路由需要两张网卡，旁路由只需要 `eth1`。缺少所需网卡时，OpenRC 不启动 `networking`，可通过串口排查。未接网线不影响启动。

## 🌐 DNS

```mermaid
flowchart LR
    D["dnsmasq :53"] --> S["SmartDNS :6053"]
    S -->|DoH| H["AliDNS / DNSPod"]
    D -. 可选 .-> M["Mihomo :1053"]
```

[SmartDNS](rootfs-overlay/etc/smartdns/smartdns.conf) 用 UDP 解析 DoH 上游域名。冷启动依赖板载 RTC 提供初始时间，联网后由 [chrony](rootfs-overlay/etc/chrony/chrony.conf) 校时。时区为 `Asia/Singapore`。

<details>
<summary>转发与队列</summary>

- 主路由只在 WAN 接收 IPv6 RA。LAN 使用固定前缀 `fd00:2000:1108:5::/64`，重拨不影响内网地址。
- [nftables](rootfs-overlay/etc/nftables.nft) 默认丢弃未匹配的入站和转发流量。WAN 启用 IPv4 NAT、双向 MSS 钳制，NAT66 仅匹配上述 LAN 前缀。
- [sysctl](rootfs-overlay/etc/sysctl.d/99-router.conf) 启用双栈转发、BBR 和 fq。
- [CAKE](rootfs-overlay/etc/conf.d/sqm-cake) 上行挂在 `ppp0`，下行经 IFB。启用后随拨号重挂。

</details>

## 💾 启动与回退

单个 ext4 根分区，按 PARTUUID 启动，无 initramfs。[首次启动](rootfs-overlay/usr/local/sbin/grow-root) 自动将备份 GPT 移至卡尾，再扩展分区和文件系统。

| 位置 | 内容 |
| --- | --- |
| 扇区 0 – 33 | 保护 MBR 和主 GPT |
| 32 KiB | U-Boot、TPL、SPL 和 BL31 |
| 16 MiB | `alpine-root` |
| 镜像末尾 2 MiB | 备份 GPT 预留空间 |

[内核升级](rootfs-overlay/usr/local/sbin/upgrade-kernel) 按版本安装 Image、DTB 和模块。U-Boot 菜单中的 `alpine` 启动新版，`alpine-prev` 用于回退。

## 🔨 构建

[GitHub Actions](.github/workflows/build.yml) 每天 04:00（新加坡时间）检查 Alpine 和 Linux 稳定版。对应 Release 的镜像、内核包及两份校验文件齐全时跳过。[手动构建](https://github.com/zzwsec/r3s/actions/workflows/build.yml)会更新同版本附件。

| 修改内容 | 入口 |
| --- | --- |
| 上游版本与发布条件 | [resolve-versions.sh](scripts/resolve-versions.sh) |
| U-Boot、rkbin 和 Linux | [build-boot.sh](scripts/build-boot.sh) · [内核选项](kernel/r3s-router.fragment) |
| APK 包和附加工具 | [install-rootfs.sh](scripts/install-rootfs.sh) |
| 预置配置、权限与 OpenRC | [overlay](rootfs-overlay/) · [configure-rootfs.sh](scripts/configure-rootfs.sh) |
| 分区与压缩 | [pack-image.sh](scripts/pack-image.sh) |
