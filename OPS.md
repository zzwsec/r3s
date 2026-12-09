# NanoPi R3S 备忘录

## 1. 写卡与首次登录

建议用 A1 / A2 级别的 MicroSD 卡（8 GB 以上）。把 `nanopi-r3s-alpine-*.img.xz` 和 `SHA256SUMS` 下载到同一目录，校验后写卡：

- **图形工具**：用 **balenaEtcher**、**Raspberry Pi Imager** 或 **Rufus** 直接选 `.img.xz` 写入，不用提前解压。
- **Linux 命令行**：

```bash
sha256sum -c SHA256SUMS
sudo umount /dev/sdX* 2>/dev/null || true
xz -dc nanopi-r3s-alpine-*.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
```

第一次通电建议先拿网线把电脑直连 R3S 的 **LAN 口（`eth1`）**，免得和上级同网段路由器撞 DHCP。插电等 15–30 秒，`grow-root` 会自动扩满根分区（日志在 `/var/log/grow-root.log`）。SSH 初始密码是 `admin`，登上去先改密码：

```bash
ssh root@192.168.5.1
passwd
```

## 2. 上机检查

```bash
# 系统信息、内核版本、BBR + FQ
fastfetch
uname -r                                  # 带 -r3s 后缀
sysctl net.ipv4.tcp_congestion_control    # bbr
sysctl net.core.default_qdisc             # fq

# 根分区扩容结果
df -h /
cat /var/log/grow-root.log

# 物理网口对应关系（eth0=fe010000.ethernet，eth1=PCIe r8169）与协商速率
readlink -f /sys/class/net/eth0/device /sys/class/net/eth1/device
ip -br addr
ethtool eth0 | grep -E 'Speed|Duplex|Link detected'
ethtool eth1 | grep -E 'Speed|Duplex|Link detected'

# 服务、防火墙、DNS 与 NTP
rc-status
nft list ruleset
dig +short mirrors.cernet.edu.cn @127.0.0.1
chronyc sources
```

## 3. 单独升级内核

构建时已经把当前 GitHub 仓库名写进了 `/usr/local/sbin/upgrade-kernel`，在路由器上直接跑：

```bash
upgrade-kernel
```

脚本会从 GitHub Releases 里找版本号最高的 `nanopi-r3s-linux-*.tar.xz`，校验 `.sha256` 后写到 `/boot/Image-<ver>`、`/boot/dtbs-<ver>/` 和 `/lib/modules/<ver>-r3s` 并跑 `depmod`，最后原子替换 `/boot/extlinux/extlinux.conf`，把当前正在跑的内核留作 `alpine-prev` 回退项。

脚本**不会自动 `reboot`**。如果没重启又连升了几版（比如 `1 -> 2 -> 3`），它会靠 `/var/lib/r3s-kernel/installed_version` 记住盘上装过的版本，只留“当前运行版”和“最新安装版”，把中间没用过的版本清掉。挑个方便断网的时间手动 `reboot` 就行。

常用参数：
- `upgrade-kernel --force`：同版本重新安装；
- `upgrade-kernel --allow-downgrade`：允许装比当前更低的版本；
- `R3S_REPO=owner/repo upgrade-kernel`：临时换别的仓库拉包；
- `GITHUB_TOKEN=ghp_xxx upgrade-kernel`：带上 Token，防匿名请求触发 GitHub API 限流。

## 4. DHCP 切 PPPoE

1. 填好宽带账号密码（保持 `0600` 权限）：

```bash
sed -i 's/CHANGE_ME_USER/你的宽带账号/g' /etc/ppp/peers/wan /etc/ppp/chap-secrets /etc/ppp/pap-secrets
sed -i 's/CHANGE_ME_PASS/你的宽带密码/g' /etc/ppp/chap-secrets /etc/ppp/pap-secrets
chmod 600 /etc/ppp/peers/wan /etc/ppp/chap-secrets /etc/ppp/pap-secrets
```

2. 改 `/etc/network/interfaces`（Alpine `ifupdown-ng` 写法，`eth0` 设成 `manual` 只负责拉起物理口，拨号走 `ppp0`）：

```text
auto lo
iface lo inet loopback

auto eth1
iface eth1 inet static
    address 192.168.5.1/24
    address fd00:2000:1108:5::1/64

auto eth0
iface eth0 inet manual
    up ip link set $IFACE up
    down ip link set $IFACE down

auto ppp0
iface ppp0 inet ppp
    ppp-provider wan
    ppp-physdev eth0
```

3. 重启网络（`nftables.nft` 里的 `WAN_IF` 已经同时包含 `eth0` 和 `ppp0`，不用改防火墙）：

```bash
rc-service networking restart
ip a show ppp0
ip -6 route show default
```

## 5. 开启 CAKE SQM 限速

先测出宽带实际能跑到的上/下行带宽，按实测值的 **85%–92%** 填进 `/etc/conf.d/sqm-cake`（家宽一般先限上行就够用，下行看情况开）：

- DHCP：`SQM_DEV="eth0"`，`SQM_OVERHEAD="18"`
- PPPoE：`SQM_DEV="ppp0"`，`SQM_OVERHEAD="34"`

```bash
rc-update add sqm-cake default
rc-service sqm-cake restart
/usr/local/sbin/sqm-cake status
```

PPPoE 掉线重拨时，`/etc/ppp/ip-up.d/90-sqm-cake` 会自动把队列重新挂到新 `ppp0` 上。

## 6. 启用 Mihomo 与切换 DNS

内核已经编进了 `TUN`、`NFT_REDIR`、`NFT_TPROXY` 和 `NFT_SOCKET`，TUN / REDIRECT / TPROXY 都能直接用。

1. 查出本机 `smartdns` 和 `nezha` 的实际 UID，填进 `/etc/mihomo/config.yaml` 的 `tun.exclude-uid`。每次重刷镜像后都要重新查一次：

```sh
id -u smartdns
id -u nezha
```

2. 检查配置并启动（服务脚本已配好 `ulimit -n 1048576`，改配置后可用 `rc-service mihomo reload` 发 `SIGHUP` 热重载）：

```bash
mihomo -t -d /etc/mihomo
rc-update add mihomo default
rc-service mihomo start
```

3. 把 `dnsmasq` 上游从 SmartDNS（`:6053`）切到 Mihomo（`:1053`）：

```bash
sed -i 's/127\.0\.0\.1#6053/127\.0\.0\.1#1053/' /etc/dnsmasq.d/10-upstream.conf
dnsmasq --test && rc-service dnsmasq restart
dig @127.0.0.1 google.com A +short
```

## 7. 启用 Nezha Agent

进程用 `nezha:nezha` 跑（只留 `cap_net_raw`）。把配置写到 `/etc/nezha-agent/config.yml`，改好属组和权限后启动：

```bash
chown root:nezha /etc/nezha-agent/config.yml
chmod 640 /etc/nezha-agent/config.yml
rc-update add nezha-agent default
rc-service nezha-agent start
```

## 8. 防火墙重载与端口转发（DNAT）

> [!WARNING]
> Alpine 自带的 `rc-service nftables stop/restart` 会跑 `nft flush ruleset`，把 Mihomo 动态建的 `table inet mihomo` 一并清掉。Mihomo 运行时改了防火墙规则，用下面的 `nft -f` 重载即可（`/etc/nftables.nft` 开头只删建 `filter` 和 `nat` 两张表）。

`/etc/nftables.nft` 末尾会自动加载 `/etc/nftables.d/*.nft`，做端口转发不用动主文件。比如把 WAN 口 TCP `8443` 转给内网 `192.168.5.50:443`，新建 `/etc/nftables.d/10-dnat.nft`：

```nft
table inet filter {
    chain forward {
        iifname $WAN_IF ip daddr 192.168.5.50 tcp dport 443 accept
    }
}

table inet nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname $WAN_IF tcp dport 8443 dnat ip to 192.168.5.50:443
    }
}
```

检查语法并加载：

```bash
nft -c -f /etc/nftables.nft && nft -f /etc/nftables.nft
```

## 9. 日常状态与配置备份

常用查看命令：

```bash
apk upgrade -U                    # 更新软件源并升级已装包
conntrack -C                      # 当前活跃连接数
conntrack -L                      # 连接跟踪明细
ss -tin                           # 本机 TCP 连接与 BBR 速率 / RTT
/usr/local/sbin/sqm-cake status   # CAKE 队列延迟、丢包和 ECN 统计
cat /var/lib/misc/dnsmasq.leases  # 内网 DHCP 租约
tail -f /var/log/messages         # 系统日志（满 1 MiB 轮转，留 5 份）
```

在电脑上一条命令打包备份常用配置：

```bash
ssh root@192.168.5.1 'tar -czf - \
  /etc/network/interfaces \
  /etc/dnsmasq.conf \
  /etc/dnsmasq.d \
  /etc/nftables.nft \
  /etc/nftables.d \
  /etc/chrony/chrony.conf \
  /etc/conf.d/sqm-cake \
  /etc/smartdns \
  /etc/mihomo \
  /etc/nezha-agent \
  /etc/ppp 2>/dev/null' > "r3s-backup-$(date +%Y%m%d).tar.gz"
```

## 10. 二次修改与排错

### 改镜像内容

- **加减预装 APK 包**：改 `scripts/install-rootfs.sh` 里的 `PACKAGES` 数组。
- **塞自定义配置或脚本**：按目标路径放进 `rootfs-overlay/`，再在 `scripts/configure-rootfs.sh` 的 `set_mode` 里补上权限（`755` / `600` / `644`）。
- **改内核编译项**：编辑 `kernel/r3s-router.fragment`（写成 `CONFIG_XXX=y` 的项在编译时都会自动检查有没有真进 `.config`）。

### 常见问题

- **接 `1.5Mbps` 串口救砖 / 回退旧内核**
  找个支持 `1500000` 波特率的 USB-TTL 接板上 3-pin Debug UART2（TX/RX 交叉接，GND 接 GND，**不要接 VCC**）：
  ```bash
  picocom -b 1500000 /dev/ttyUSB0
  ```
  如果更完新内核起不来，可以在开机 U-Boot `extlinux` 串口菜单里选 `alpine-prev` 进旧内核；没串口的话把卡拔下来挂到电脑上，把 `/boot/extlinux/extlinux.conf` 开头的 `default alpine` 改成 `default alpine-prev` 即可。

- **克隆到更大的 SD 卡后容量没变**
  删掉标记文件再手动跑一次扩容脚本：
  ```bash
  rm -f /var/lib/grow-root.done
  /usr/local/sbin/grow-root
  df -h /
  ```

- **想把两个物理网口的 WAN / LAN 对调**
  把 `/etc/network/interfaces`、`/etc/dnsmasq.conf`、`/etc/nftables.nft`（以及有用的 `/etc/conf.d/sqm-cake`、`/etc/ppp/peers/wan`）里的 `eth0` 和 `eth1` 互换，重启生效。

- **Actions 构建报错**
  - `Resource not accessible by integration`：新仓库需要在 **Settings → Actions → General → Workflow permissions** 勾上 **Read and write permissions**。
  - `Kconfig 未生效: 期望 CONFIG_XXX=y`：`kernel/r3s-router.fragment` 里加的选项缺前置 `depends on` 依赖，或者新内核改了符号名。
