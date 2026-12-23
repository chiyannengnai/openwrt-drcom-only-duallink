# 5G 中继校园网配置示例

插件**不改无线配置**：它只认一个已经拿到校园网 IP 的 STA 接口。下面是在 MT7615E / OpenWrt 24.10 这一类“同一 5GHz radio 同时提供 AP 和 STA”环境的示例，SSID、BSSID、信道和接口名都要换成你自己的。

> 先备份：`cp /etc/config/wireless /root/wireless.before-drcom`、`cp /etc/config/network /root/network.before-drcom`。错误的无线配置可能让管理 Wi-Fi 断开；最好保留有线 LAN 或串口作为后路。

## 1. 确认无线能力

```sh
iw dev                 # 看已有的 phyX-apX / phyX-staX 名字
iw list                # 看 5GHz radio 支持 managed + AP 模式
```

同一射频的 AP 与 STA 必须在同一信道上工作（许多 MT76 驱动是 `#channels <= 1`）。先用扫描看到目标校园网 SSID 及其信道，再把该 radio 的信道固定到同一信道。开放认证的校园 Wi-Fi 用 `encryption 'none'`；有密码的按普通 WPA2 填。

## 2. 加一个 STA 无线接口和对应的 DHCP 接口（示例）

```sh
# 例：radio1 是 5GHz，phy1-sta0 是之后自动生成的 STA 接口名
uci set wireless.radio1.channel='149'
uci set wireless.radio1.htmode='VHT80'   # 如果校园 AP 是 20MHz，也可以设 VHT20
uci set wireless.campuswifi='wifi-iface'
uci set wireless.campuswifi.device='radio1'
uci set wireless.campuswifi.network='wwan'
uci set wireless.campuswifi.mode='sta'
uci set wireless.campuswifi.ssid='你的校园网SSID'
uci set wireless.campuswifi.bssid='校园AP的BSSID'
uci set wireless.campuswifi.encryption='none'
uci set wireless.campuswifi.disabled='0'
uci set wireless.campuswifi.wds='0'

uci set network.wwan='interface'
uci set network.wwan.proto='dhcp'
uci set network.wwan.metric='40'
uci set network.wwan.peerdns='1'
uci set network.wwan.defaultroute='1'

# 把 wwan 加入防火墙 wan 区域（开启 NAT 伪装并允许 lan 转发到 wwan）
# 请先用 uci show firewall | grep "=zone" 确认 wan 区域是否为 @zone[1]
uci add_list firewall.@zone[1].network='wwan'

# 原 AP 保持自己的 network=lan、mode=ap、SSID/密码不变
uci commit wireless
uci commit network
uci commit firewall
/etc/init.d/firewall reload
wifi reload
```

等待 5–10 秒后检查：

```sh
iw dev                       # 应出现类似 phy1-sta0 的 managed 接口
ip -4 addr show dev phy1-sta0
ip -4 route show default
```

看到 `phy1-sta0` 有校园网 IP 和默认网关且能访问校园网后，再配置 Dr.COM 守护：

```sh
uci set drcom.main.wifi_device='phy1-sta0'
uci set drcom.main.wifi_username='你的 5G 中继账号'   # 可与有线账号相同
uci set drcom.main.wifi_password='对应密码'
uci set drcom.main.wifi_enabled='1'
uci commit drcom
/etc/init.d/drcom restart
```

注意：

- `wifi_username` **可以填与有线相同的账号**：5G 中继会按 Android 手机身份登录（`terminal_type=2`、`R6=1` 和手机 UA/请求头），参考学校实测同账号的有线 PC、路由器中继和真实手机可同时在线。是否允许多终端并发由学校/Dr.COM 策略决定；若你所在学校仍会互踢，请改用另一个账号。
- 务必确认 `wwan` 已加入防火墙的 `wan` 区域并开启 NAT 伪装（Masquerading），否则路由器本机探测与登录会显示正常，但局域网客户端分流到 `phy1-sta0` 的流量会无法上网。
- 如果你的 STA 还处于“已关联但未获 IP”的状态，先检查 DHCP 和无线信号再看 `drcom.log`；插件不会帮你修无线。
- 不想用中继时，页面关闭“启用 5G 中继校园网线路”即可（`wifi_enabled=0`），不用动无线配置。
- 没有 USB CPE 时保留默认 `cpe_device='usb0'` 即可；`usb0` 不存在时 CPE 探测失败会自动跳过，不影响双校园线/单线逻辑。

## 若中继速度很慢

`iw dev phy1-sta0 link` 可以看实际的 MCS/信道宽度/信号。常见瓶颈是校园 AP 把每个终端限制在 20MHz，或学校对每个账号限速；这不是路由器负载均衡能解决的。加权比例只是决定**新连接**走哪一条线，不是把单条连接拆开叠加。
