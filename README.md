# openwrt-drcom-only-duallink

**仅适用于 Dr.COM 网页门户认证的 OpenWrt 双线负载均衡 + CPE 保底插件。**

一个带 LuCI 页面的 OpenWrt / ImmortalWrt 校园网守护插件：把**有线 WAN 校园网**和**5G 无线中继校园网**按新连接做加权分流，任一路掉线时自动由另一条校园线承担，两条都不可用时切到 **USB CPE** 保底；校园网重新登录并稳定后自动回到分流。

> **Only for Dr.COM web portals.** This project is not a PPPoE / 802.1X / Ruijie / generic router dialer. It is tested on ImmortalWrt 24.10.4 (nftables/fw4, procd, BusyBox ash) with a wired Dr.COM portal and a 5 GHz STA relay. Other OpenWrt versions, other hardware and other Dr.COM deployments are untested.

![LuCI 页面（示意，账号与密码已留空）](docs/drcom-duallink-luci.png)

## 功能

- **双校园线按连接加权分流**：走有线的新连接约占 90%（LuCI 可选 50–90%），其余走 5G 中继；同一个五元组连接始终走同一路，不会把单条连接拆开。
- **两条校园线各自自动登录**：每路有自己的账号、密码、退避时间和状态；掉线后独立重试，连续探测通过并稳定 20 秒后才重新加入。
- **5G 中继可按手机身份登录（v1.0.5）**：根据 realme RMX6688 / Android 16 的真实抓包，5G 中继分支使用该 Android UA、`terminal_type=2`、`R6=1`、`Referer` 和 `X-Requested-With: mark.via`；有线 WAN 仍使用原来的 PC 登录参数。参考学校实测同一账号可让有线 PC、路由器 5G 中继（模拟手机）和真实手机同时在线。
- **CPE 第三路保底**：两条校园线都不可用时，默认出口自动改为 USB CPE（`usb0`）。CPE 的内网管理地址仍然走主表，不受默认线路影响。
- **轻量 HTTP 优先、HTTPS 多目标兜底健康探测**：每路先请求小米 `generate_204`（204 且空正文），再请求百度 `robots.txt`（200 且含 `Baiduspider`），通常第一个请求就成功；HTTP 失败或被门户劫持时，才依次尝试阿里云、小米、百度的 HTTPS 目标。所有目标都校验预期状态和正文，单个请求最多等 4 秒；三条线路并行、每路顺序回退、成功即停。正常路径只发三次轻量 HTTP，避免每轮三路 TLS 握手占用 MT7621 的 CPU；HTTPS 校验证书，门户劫持页不会通过。另保留不经 DNS 的 `https://223.5.5.5/resolve?name=www.aliyun.com&type=A` HTTPS 兜底：阿里云域名解析失败时立即尝试，三个域名目标都未成功时也会最后再试；要求 HTTP 200 且正文含 `"Status":0`，仍校验证书。
- **LuCI 管理页**：服务开关、两路校园网账号/密码、5G 中继开关、有线占比（50/60/70/80/90%）、三路线路状态、最近事件、日志、**三路流量统计**（今日/本月/累计，下行/上行/合计）。
- **低冲突路由设计**：均衡用 nftables `meta mark` + 五元组 jhash，不占用 `ct mark`；可与启用 `ct mark` 的 UA2F 共存。
- 不依赖 mwan3；停止/卸载服务时会清理它加的 `ip rule`、路由表 100/101/91、metric 10 默认路由和 `inet drcom_lb` 表。

## 适用范围（先看这里）

**必须**满足：

1. 校园网使用 **Dr.COM 网页门户登录**（脚本调用 `http://<server>/drcom/login`，读取 JSONP `result:1` / `Error code: 205` / `result:0`）。
2. 路由器是 **OpenWrt 24.10 / ImmortalWrt 24.10** 或相近的 fw4 + nftables + procd 系统，且有 `curl`、`ca-bundle`（HTTPS 证书）、`nft`、BusyBox `ip`（支持 `ip rule ... fwmark` 和 `iif lo`）和 `uci`。
3. 有线 WAN 能直接 DHCP 得到校园网地址；USB CPE 通过 `usb0` 提供 DHCP 地址/默认网关（可选）。
4. 双线同时在线可以使用两个不同的 Dr.COM 账号；**也可以在 5G 中继填写与有线相同的账号**——中继分支会按 Android 手机身份登录，参考学校实测可与同账号的有线 PC、真实手机并存。同账号能否多终端并发由学校/Dr.COM 策略决定，其他学校不保证；若互踢请改用两个账号，本项目不能绕过学校限制。

**不适用**：PPPoE、802.1X、Ruijie、普通宽带拨号、需要客户端自绘/特殊加密的 Dr.COM 版本、只有手机网页认证的环境。默认 Dr.COM 门户地址是 `10.255.255.222`；不同学校的服务器地址和登录字段可能不同，需要自行改 `/etc/config/drcom` 的 `server` 等参数并核对脚本。

作者在 **ImmortalWrt 24.10.4（JDCloud RE-SP-01B / MT7621，fw4，nftables v1.1.1）** 上实测，其他型号/版本未保证。无线中继部分还依赖你的 Wi-Fi 驱动是否支持 STA 与 AP 同时工作。

## 安装

### 方法一：Releases 中的 IPK（推荐）

1. 从 [Releases](https://github.com/chiyannengnai/openwrt-drcom-only-duallink/releases) 下载 `luci-app-drcom-duallink_1.0.6-1_all.ipk`（以及 `.sha256`）。
2. 上传到路由器的 `/tmp/`，然后 SSH 安装：

```sh
opkg update
opkg install /tmp/luci-app-drcom-duallink_1.0.6-1_all.ipk
```

依赖：`luci-base`、`luci-compat`、`rpcd-mod-luci`、`curl`、`ca-bundle`、`firewall4`、`uci`（LuCI 常用环境基本已安装）。

安装包会把文件放到：

```
/etc/drcom.sh
/etc/init.d/drcom
/etc/config/drcom
/www/luci-static/resources/view/drcom.js
/usr/share/luci/menu.d/luci-app-drcom.json
/usr/share/rpcd/acl.d/luci-app-drcom.json
```

默认配置是**停用**且**没有任何账号密码**。第一次安装时请先完成下面的“配置”，再在页面里打开“启用自动切换与双线均衡”。

### 方法二：手动复制（便于开发）

```sh
# 从仓库根目录上传 files/ 下的文件到路由器根目录（覆盖前请备份）
scp -r files/* root@192.168.1.1:/
ssh root@192.168.1.1
chmod 755 /etc/drcom.sh /etc/init.d/drcom
chmod 600 /etc/config/drcom
/etc/init.d/rpcd reload
```

如果 `files/` 之下没有 `/etc/config/drcom`，可以手动创建；仓库里的模板就在 `files/etc/config/drcom`。

### 必须先检查：接口 metric

脚本会加 `metric 10` 的默认路由来接管出口，所以**普通 DHCP 路由的 metric 必须大于 10**。否则系统默认路由会压过它，状态显示正常但流量不走预期线路。作者环境的设置：

```sh
uci set network.wan.metric='20'          # 有线校园网
uci set network.wwan.metric='40'         # 5G 中继校园网（你的名字可能是别的）
# CPE 的 DHCP 接口也用 metric 30（作者环境是旧的 wan5g 接口，设备 usb0）
uci commit network
/etc/init.d/network reload
```

请按你的 `network` 配置确认接口名。`wan`、`wan5g`、`wwan` 之外的名字也可以，只要把实际设备名填进 `drcom.main` 的 `wan_device` / `wifi_device` / `cpe_device`，并把该接口的 metric 设为 20/40/30 左右。

## 配置

### LuCI（最方便）

浏览器打开 `http://路由器IP/cgi-bin/luci/` → **服务 → 校园网自动切换**（直达 `/cgi-bin/luci/admin/services/drcom`）：

1. 填**有线校园网账号 / 密码**；
2. 如果要使用 5G 中继，另开“启用 5G 中继校园网”，填 5G 中继账号/密码；**可以填与有线相同的账号**（中继分支按手机身份登录；若学校不允许同账号多终端，再填另一个账号），并按 [5G 中继配置](docs/5g-relay.md) 先把 Wi-Fi STA 和对应的 DHCP 接口配好；
3. 确认接口 metric（见上）；
4. 打开“启用自动切换与双线均衡”，点“保存并应用”。

### UCI 命令行（有线 + CPE 的最小示例）

```sh
uci set drcom.main.server='10.255.255.222'   # 按你学校的 Dr.COM 门户 IP 改
uci set drcom.main.username='你的有线账号'
uci set drcom.main.password='你的有线密码'
uci set drcom.main.enabled='1'
uci set drcom.main.wifi_enabled='0'          # 不用 5G 中继时保持 0
uci set network.wan.metric='20'
uci commit drcom
uci commit network
/etc/init.d/network reload
/etc/init.d/drcom enable
/etc/init.d/drcom restart
```

要启用 5G 中继（先按 [docs/5g-relay.md](docs/5g-relay.md) 建好 STA 接口）：

```sh
uci set drcom.main.wifi_enabled='1'
uci set drcom.main.wifi_username='你的 5G 中继账号'   # 可与有线账号相同
uci set drcom.main.wifi_password='对应密码'
uci set drcom.main.wifi_device='phy1-sta0'  # 你的 STA 接口名，用 iw dev 查
uci set drcom.main.wan_share='90'           # 10–90；LuCI 提供 50–90
uci commit drcom
/etc/init.d/drcom restart
```

配置在 `/etc/config/drcom`（建议权限 600）；仓库和 Release 包里没有任何真实账号密码，只有空字符串。

可选 UCI 项：

| 选项 | 默认 | 说明 |
|---|---|---|
| `enabled` | `0`（仓库模板）/ `1`（运行） | 总开关；关闭会停止守护进程并撤销规则 |
| `username` / `password` | 空 | 有线 Dr.COM 账号/密码 |
| `server` | `10.255.255.222` | Dr.COM 门户服务器 |
| `r1` / `r2` / `r3` / `r6` | `0` / 空 / `0` / `0` | 有线 WAN 的 Dr.COM 登录参数；5G 中继分支按手机登录固定使用 `R6=1`（其余 R 参数沿用原值） |
| `wan_device` | `wan` | 有线接口名 |
| `wifi_enabled` | `0`（仓库模板） | 是否把 5G 中继作为第二路校园网 |
| `wifi_username` / `wifi_password` | 空 | 5G 中继的账号/密码；**可以填与有线相同的账号**（中继按手机身份登录），若学校限制同账号多终端则填另一个账号 |
| `wifi_device` | `phy1-sta0` | 5G STA 接口名（用 `iw dev` 查） |
| `cpe_device` | `usb0` | USB CPE 的网卡名；没有 CPE 时保留默认即可 |
| `lan_device` | `br-lan` | 做分流的 LAN 网桥接口名 |
| `wan_share` | `90` | 新连接走有线的百分比，10–90；仅双线同时在线且为 IPv4 TCP/UDP 时生效 |

### 5G 中继的无线部分

**插件不改无线配置**，它只把已经连到校园 Wi-Fi 的 STA 接口当作第二路。完整的 UCI 示例（无线 radio/phy 名、SSID、BSSID、信道都要换成你的）见 [docs/5g-relay.md](docs/5g-relay.md)。

## LuCI 页面

页面会显示：

- **基本设置**：启用开关、有线账号/密码、5G 中继开关、中继账号/密码、新连接有线占比；
- **运行状态**：`双线均衡（有线 + 5G 中继）` / `仅校园网有线在线` / `仅 5G 中继校园网在线` / `CPE 保底` / `等待网络恢复` / `服务已停止`，以及三路的在线、参与均衡、IP、下次登录时间和最近事件；
- **流量统计**：有线、5G 中继、CPE 各自的今日、本月、累计 ↓/↑/合计，每 3 秒刷新。

流量来自 `/sys/class/net/{wan,phy1-sta0,usb0}/statistics` 的网卡字节计数；包含协议开销、探测/管理流量，**不是运营商计费口径**。累计/日/月数据保存在 `/etc/drcom_traffic.db`，每 300 秒或停服时写入。

## 工作方式（简述）

1. **探测**：每 2 秒同时探测有线、5G 中继、CPE 三路。同一路内先试轻量 HTTP：小米 `generate_204`（要求 204 且正文为空）、百度 `robots.txt`（要求 200 且含 `Baiduspider`）；任一成功即停止。两个 HTTP 目标都失败时，才依次试阿里云、小米、百度的 HTTPS 目标（校验证书）；单个请求最多等 4 秒，三条线路并行、同一路内顺序回退。若阿里云 HTTPS 域名解析失败，会提前用不经 DNS 的 `https://223.5.5.5/resolve?name=www.aliyun.com&type=A` 兜底；三个 HTTPS 域名目标都失败时也会最后再试（HTTP 200 且正文含 `"Status":0`，仍校验证书）。每路用一条 `iif lo from <源IP> lookup <自己的表>` 的 `ip rule` 锁定本机流量到 100 / 101 / 91，`curl --interface` 绑定源地址，因此不会因默认线路不同而测错线，目的地换 IP 也不受影响。探测和登录都不依赖 ICMP ping。
2. **判定**：在线的一路连续 2 次失败就移出；掉线的路按 10→20→40→80→160→180 秒退避登录自己的账号（接口 205 等 45 秒，`result:0` 的冻结时间 + 15 秒，最多 300 秒）。登录返回成功并联网验证后，还要连续通过探测且稳定 20 秒才重新加入。
3. **模式**：`bond`（两路校园线都在）→ `wan` 或 `wifi`（仅一路）→ `cpe`（两路都不可用且 CPE 在线）→ `none`（都不可用，等恢复）。每次切换会清 conntrack / fw4 flowtable。
4. **加权分流**：`nft inet drcom_lb` 在 prerouting 先让来自 `br-lan` 且目的地属于回环、私网、链路本地、组播、广播或保留地址范围（`skip_dst`）的包直接 `return`，不参与打标；其余公网 IPv4 TCP/UDP 流量按五元组 `jhash mod 100`，哈希值小于 `100 - wan_share` 的写 `meta mark 1` → `ip rule pref 170 fwmark 0x1 lookup 101`（5G 中继）；其余走 main 表里的 metric 10 有线默认路由。`ip rule pref 150` 额外把 `192.168.0.0/16` 留给 main 表，保证 CPE 管理页等内网访问不被误分流。
5. **不占 ct mark**：UA2F 会用 `ct mark` 的 44 做 HTTP 排队；本插件只用 `meta mark` 做路由分流，两者互不冲突。
6. **网关同步**：即使双线模式没有变化，也会用最新网关刷新主表的 metric 10 路由；读取上游网关时会跳过脚本自己加的那条 metric 10 路由，避免网关变化后仍沿用旧网关。
7. **密码不经命令行**：登录/注销时密码通过标准输入管道交给 `curl --data-urlencode upass@-`，不出现在进程参数里。

## 运行与排障

```sh
sh /etc/drcom.sh check       # 三路在线/地址、ip rule、路由表、nft 表、当前比例
cat /tmp/drcom.status.json    # 当前状态 JSON（links/traffic）
tail -n 50 /tmp/drcom.log     # 最近日志
/etc/init.d/drcom restart     # 修改配置/脚本后重启（LuCI 保存会自动 reload）
/etc/init.d/drcom enabled     # 返回 0 表示开机自启
iw dev                        # 查看 5G STA 接口名
ip rule show; ip route show default
nft list table inet drcom_lb
```

常见问题：

- **状态一直 `none` / 登录不成功**：查 `server` 是否为你学校的 Dr.COM 门户 IP、`curl` 能否直接访问它、账号是否被踢；`/tmp/drcom.log` 会写探测和登录结果，但不会写密码。
- **状态 `bond` 但速度不叠加**：插件按**连接**分流，单连接永远走一条线；两条线的套餐上限、信号速率也各自受限。作者环境中 8 条连接总共只有约 90 Mbps（有线 69–84、5G 中继约 10–11 Mbps），不是 200 Mbps，详见 [已知限制](#已知限制)。
- **单路掉线后恢复很慢**：正常就是要连续探测 + 20 秒稳定，避免校园网关抖一下就提前切回。
- **用了 UA2F 后 HTTP 不分流**：若启用 UA2F，需要关闭 fw4 的 flow offloading，否则转发流量会绕过 UA2F；分流失效方面本插件已不再依赖 ct mark。关闭 offload 会增加 CPU 软转发负载。
- **用了 UA2F 4.10.2 时 HTTP 80 突然全部超时**：UA2F 4.10.2 的 conntrack 重试路径新建 NFQUEUE 时漏了 `NFQNL_COPY_PACKET`；在清空 conntrack 等情况下触发后，内核会把 HTTP 80 包排队但不送给用户态，表现为连接超时，而 HTTPS 正常。`/proc/net/netfilter/nfnetlink_queue` 第 4 列会从 `2` 变成 `0`；重启 UA2F 可临时恢复。本仓库不包含 UA2F；长期使用时请给 UA2F 打上恢复 copy packet 参数的补丁，并可用定时检查该列为 `0` 后重启 UA2F 的 watchdog 兜底。
- **想关闭 5G 中继但保留无线连接**：页面取消“启用 5G 中继校园网线路”（`wifi_enabled=0`）后，`phy1-sta0` 仍可保持关联，只是不参与校园网分流/登录。
- **完全停用**：页面取消“启用自动切换与双线均衡”，或

```sh
/etc/init.d/drcom stop
/etc/init.d/drcom disable
```

停止时脚本会删除它加的 ip rule（150/170/190/191/192/195/196）、表 100/101/91、metric 10 默认路由和 `inet drcom_lb` 表。彻底卸载时可 `opkg remove luci-app-drcom-duallink` 并自行确认 `/etc/config/drcom`、`/etc/drcom_traffic.db` 及备份是否删除；恢复系统原来路由/防火墙请用你自己的备份。

## 可选：轻量指纹一致性

本仓库**不包含也不自动开启** UA2F、TTL 修改或 flow-offload 设置。如果你自己另外安装使用：

- `luci-app-ua2f`（改写 HTTP User-Agent 等）：要让它看到 LAN 转发流量，需关闭 `firewall.@defaults[0].flow_offloading` / `flow_offloading_hw`；本插件的 jhash 写 `meta mark`，与 UA2F 的 `ct mark` 不冲突。
- `/etc/nftables.d/*.nft` 里设置 WAN TTL/hoplimit 之类，属于你自己的网络栈调整，不随本包分发。

这些只是普通的浏览器/主机指纹一致性处理，**不能保证不被学校识别或与“多设备检测”对抗**，请遵守学校网络使用规定。

## 已知限制

- **不是带宽叠加器**：按新连接加权，同一条连接不能同时走两条线；总吞吐受每张校园网账号的套餐、学校 AP 的频率/速率和 Wi-Fi 中继质量限制。作者参考环境（100 Mbps 有线 + 173.3 Mbit/s 的 5 GHz STA）实测 8 连接约 90 Mbps，有线单路约 69–84 Mbps，5G 中继单路约 10–11 Mbps，未达到 200 Mbps。
- 只处理 IPv4 TCP/UDP 的加权；其他 IPv4 协议及 IPv6 不会被本插件分流，仍由系统默认路由决定。
- 单线认证字段按原脚本的 `DDDDD` / `upass` / `0MKKey=123456` / `R1,R2,R3,R6` 发送；不同学校门户可能要吃额外参数或使用别的认证流程。
- 本项目不负责配置 Wi-Fi STA 驱动；驱动必须支持 STA+AP 同射频时的同信道约束（常见 MT76 设备可用 `iw list` 查看）。
- 已验证的路由器是 ImmortalWrt 24.10.4；其他版本、其他 CPU 和 mwan3 同装是否冲突未验证。本插件使用路由表 100/101/91 和 ip rule 150/170/190–196，若你已用这些编号/表请先调整。
- 真实“学校踢线”如与普通掉线行为相同会走同一套探测→切换→重登路径；作者已验证探测阻断切换 / 单路故障 / CPE 保底 / 自动重登 / 重启自启。

## 来源与许可

最初由作者在自己的校园网环境中逐步改成双线版。参考环境：JDCloud RE-SP-01B（MT7621），ImmortalWrt 24.10.4，wired WAN + MT7615E 2.4/5 GHz AP + STA relay + USB RNDIS CPE。

仓库与 Release 不含任何真实学号、密码、Wi-Fi BSSID 或校园网 IP。开源协议：[MIT](LICENSE)。欢迎在 Issues 报告兼容的学校/设备、Dr.COM 门户差异或 bug；请**不要**在 issue/日志里贴学号、密码或完整配置。
