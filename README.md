# NanoPi R3S · Alpine Linux

[![构建状态](https://github.com/zzwsec/r3s/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/zzwsec/r3s/actions/workflows/build.yml)

[下载固件](https://github.com/zzwsec/r3s/releases/latest) · [管理手册](OPS.md)

R3S 默认使用 PPPoE 拨号，光猫需设为桥接模式。

<a name="flash"></a>

## 1. 写入镜像

Windows 下用 [Rufus](https://rufus.ie/zh/) 将 `nanopi-r3s-*.img.xz` 写入 microSD 卡。

<details>
<summary>在 Linux 下写入镜像</summary>

将镜像和同名 `.sha256` 文件放在同一目录。

```sh
# 核对 microSD 卡的设备名和挂载点
lsblk -o NAME,SIZE,MODEL,MOUNTPOINTS
```

按容量和型号确认 microSD 卡，卸载卡上所有分区。`disk` 填整盘路径，写入会覆盖全盘。

```bash
# 校验镜像，校验通过后解压并写入整张卡
(
    set -eo pipefail
    image='nanopi-r3s-<alpine>-<linux>.img.xz'
    disk=/dev/sdX
    sha256sum -c "${image}.sha256"
    xz -dc "$image" | sudo dd of="$disk" bs=4M conv=fsync status=progress
)
```

</details>

<a name="login"></a>

## 2. 接线与登录

断电插卡，按下表接线后通电。

| R3S 网口 | 连接设备 |
| --- | --- |
| WAN（`eth0`） | 光猫的桥接网口 |
| LAN（`eth1`） | 电脑，设为自动获取 IP 地址和 DNS |

首次启动时系统会自动扩容。等电脑获取 `192.168.5.x` 地址后再登录，初始密码为 `admin`。

```sh
# 在电脑上通过 SSH 登录 R3S
ssh root@192.168.5.1
```

```sh
# 修改 R3S 的 root 密码
passwd
```

<a name="wan"></a>

## 3. 配置 PPPoE

```sh
# 检查 WAN 口的链路状态
ip -br link show eth0
```

若显示 `NO-CARRIER`，先检查网线和光猫端口。同时出现 `UP` 和 `LOWER_UP` 表示链路已接通。

```sh
# 填写运营商提供的宽带账号和密码
account='宽带账号'
password='宽带密码'

# 替换拨号配置和认证文件中的出厂占位符
sed -i -e "s|CHANGE_ME_USER|$account|" \
       -e "s|CHANGE_ME_PASS|$password|" \
       /etc/ppp/peers/wan /etc/ppp/chap-secrets /etc/ppp/pap-secrets
```

```sh
# 重启 R3S，系统会自动启用 eth0 并拨号
reboot
```

<a name="online"></a>

## 4. 验证联网

重启后执行 `ssh root@192.168.5.1`，用新密码登录。

```sh
# 查看 ppp0 获得的 IPv4 地址
ip -4 -br addr show ppp0

# 核对 IPv4 默认路由
ip -4 route show default

# 通过本机 dnsmasq 查询 A 记录
dig @127.0.0.1 example.com A +time=2 +tries=1
```

- [ ] `ppp0` 显示 `UP`，并已获得 IPv4 地址。
- [ ] 默认路由包含 `default dev ppp0`。
- [ ] `dig` 的 `ANSWER SECTION` 中有 A 记录。
- [ ] 电脑能打开网页。

<details>
<summary>拨号失败或无法上网</summary>

```sh
# 查看最近 20 条拨号日志
grep -Ei 'pppd|pppoe|PADO|CHAP|PAP' /var/log/messages | tail -n 20
```

| 现象 | 优先检查 |
| --- | --- |
| PADO 超时 | WAN 口应连接光猫的桥接端口 |
| CHAP 或 PAP 认证失败 | [修改账号或密码并重新拨号](OPS.md#redial) |
| 能 ping 通 `223.5.5.5`，但域名解析失败 | [检查 SmartDNS 和 dnsmasq](OPS.md#dns) |
| 只有电脑无法上网 | 电脑的网关和 DNS 都应为 `192.168.5.1` |

</details>
