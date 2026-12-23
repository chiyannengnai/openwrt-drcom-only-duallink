#!/bin/sh
# ============================================================
# 校园网（有线 + 5G 无线中继）双线 + USB CPE 保底守护脚本
# v9  for OpenWrt 24.10 (ImmortalWrt), busybox ash
#
# 架构:
#   - 有线 WAN（wan，账号 USER/PASS）和 5G 中继（phy1-sta0，账号
#     WIFI_USER/WIFI_PASS）账号可相同也可不同。WiFi 分支按 Android 手机
#     特征登录；同账号能否多终端并发取决于学校策略，参考学校实测可并存。
#   - 表 100/101/91 分别给 有线/无线/CPE 做源+目的探测和认证路由，
#     探测/登录永远绑定源 IP 并用规则锁定到自己的表，不依赖主路由。
#   - 默认路由：netifd 保持 wan metric 20、wwan metric 40、CPE metric 30。
#     守护进程用 metric 10 的默认路由决定局域网出口：
#       bond  -> metric10 via 有线 + nft 按连接加权打 mark（0 有线 / 1 无线）
#       wan   -> metric10 via 有线
#       wifi  -> metric10 via 5G 中继
#       cpe   -> metric10 via CPE
#       none  -> 不加覆盖
#   - 每轮三路并发；每路先试轻量 HTTP 204 和百度 robots.txt，均不可用时再依次
#     回退到 HTTPS 阿里/小米/百度（4 秒超时，成功即停、HTTPS 校验证书）。
#     正常路径不建立 TLS，避免每次探测都消耗 MT7621 的 CPU。
#     任何一路连续 2 次探测失败就移出，只有另一条校园线可用就单线，两条
#     都不可用才用 CPE。
#     掉线那一路按 10s 起步退避重新登录；
#     接口返回成功且联网验证后，还要连续 2 次探测成功并稳定 20 秒才重新加入。
#   - 每路一条本机源地址规则（pref190/191/192 + iif lo from 自己的 IP lookup
#     自己的表 100/101/91）。curl --interface 绑定源地址后，探测和认证网关
#     都固定走自己的出口；只匹配本机生成的包，不碰转发。
#   - bond 时 pref170 fwmark 0x1 lookup 101，nft 在 prerouting 对来自
#     br-lan 的 IPv4 TCP/UDP 按五元组 jhash 对 100 取模：落在 wan_share %
#     内写 meta mark 0（走有线），其余写 1（走 5G 中继），同一连接稳定；
#     回环、私网、链路本地、组播/广播及保留/测试网段会在打标前直接 return，
#     留在 main 表，不会被送入 5G 中继。不用 ct mark，避免被 UA2F 的 HTTP
#     标记覆盖；pref150 另外把 192.168.0.0/16 留给 main。
#   - 流量统计按 wan / phy1-sta0 / usb0 网卡收发的字节累计；分今日、本月、
#     累计；保存在 /etc/drcom_traffic.db（兼容 v8 数据，新增 WIFI 字段）。
#   - 不使用 mwan3、不重拨 WAN、不改 netifd 的动态路由和防火墙 offload 设置。
#     启动/退出都会清理本脚本的规则、表 100/101/91、metric10 和 nft 表。
#
# 配置: /etc/config/drcom 的 drcom.main（可在 LuCI 服务菜单里改）
# 调试: /etc/drcom.sh status | check | cleanup | help
# ============================================================

. /lib/functions.sh

# ---------- 固定参数 ----------
LOG="/tmp/drcom.log"
LOCK="/tmp/drcom.lock"
STATUS_FILE="/tmp/drcom.status.json"
TRAFFIC_FILE="/etc/drcom_traffic.db"

WAN_TABLE=100
WIFI_TABLE=101
CPE_TABLE=91
PREF_GUARD=150
PREF_FWMARK=170
PREF_WAN_PROBE=190
PREF_WIFI_PROBE=191
PREF_CPE_PROBE=192
PREF_WAN_PORTAL=195
PREF_WIFI_PORTAL=196
ACTIVE_METRIC=10
LAN_GUARD="192.168.0.0/16"
CHECK_TIMEOUT=4
LOOP_SLEEP=2
TRAFFIC_SAVE_INTERVAL=300
FAIL_LIMIT=2
RECOVER_LIMIT=2
RECOVER_HOLD=20
LOGIN_FIRST=10
LOGIN_MAX=180
COOL_205=45

# 默认值；load_config 会从 UCI 覆盖
ENABLED=1
USER=""
PASS=""
WIFI_ENABLED=1
WIFI_USER=""
WIFI_PASS=""
WAN_SHARE=90
SRV="10.255.255.222"
R1="0"
R2=""
R3="0"
R6="0"
WAN_DEV="wan"
WIFI_DEV="phy1-sta0"
CPE_DEV="usb0"
LAN_DEV="br-lan"
HTTP_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
# 2026-12-23 手机真实登录抓包：realme RMX6688 / Android 16 / Chrome 159。
MOBILE_UA="Mozilla/5.0 (Linux; Android 16; RMX6688 Build/BP2A.250605.015) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.8154.107 Mobile Safari/537.36"

# 运行期变量
STOP=0
STATE="none"
STATE_SINCE=0
PATH_MODE=""
LAST_EVENT=""
NOW=0
# 空串表示未刷新，用到时由 ${UPNOW:-$(uptime_sec)} 按需取；主循环里每轮会刷新。
UPNOW=""
RULES_KEY=""
SYNC_QUIET=0

WAN_IP=""
WAN_GW=""
WAN_CIDR=""
WAN_KEY=""
WAN_ONLINE=0
WAN_ACTIVE=0
WAN_FAIL=0
WAN_STREAK=0
WAN_SINCE=0
WAN_NEXT=0
WAN_BACKOFF=10
WIFI_IP=""
WIFI_GW=""
WIFI_CIDR=""
WIFI_KEY=""
WIFI_ONLINE=0
WIFI_ACTIVE=0
WIFI_FAIL=0
WIFI_STREAK=0
WIFI_SINCE=0
WIFI_NEXT=0
WIFI_BACKOFF=10
CPE_IP=""
CPE_GW=""
CPE_CIDR=""
CPE_HAS_DEFAULT=0
CPE_KEY=""
CPE_ONLINE=0

# 流量统计（字节；RX=下行，TX=上行）
TR_LOADED=0
TR_DIRTY=0
TR_LAST_SAVE=0
TR_LAST_SAVE_UP=0
TR_SINCE=0
TR_DAY=""
TR_MONTH=""
TR_TOT_WAN_RX=0
TR_TOT_WAN_TX=0
TR_TOT_WIFI_RX=0
TR_TOT_WIFI_TX=0
TR_TOT_CPE_RX=0
TR_TOT_CPE_TX=0
TR_DAY_WAN_RX=0
TR_DAY_WAN_TX=0
TR_DAY_WIFI_RX=0
TR_DAY_WIFI_TX=0
TR_DAY_CPE_RX=0
TR_DAY_CPE_TX=0
TR_MONTH_WAN_RX=0
TR_MONTH_WAN_TX=0
TR_MONTH_WIFI_RX=0
TR_MONTH_WIFI_TX=0
TR_MONTH_CPE_RX=0
TR_MONTH_CPE_TX=0
RT_WAN_RX=""
RT_WAN_TX=""
RT_WIFI_RX=""
RT_WIFI_TX=""
RT_CPE_RX=""
RT_CPE_TX=""

# ---------- 日志 / 配置 ----------
log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
    local sz
    sz=$(wc -c < "$LOG" 2>/dev/null)
    if [ -n "$sz" ] && [ "$sz" -gt 262144 ]; then
        tail -n 600 "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv "$LOG.tmp.$$" "$LOG"
    fi
}

note() {
    LAST_EVENT="$1"
    log "$1"
}

load_config() {
    config_load drcom
    config_get_bool ENABLED main enabled 1
    config_get USER main username ''
    config_get PASS main password ''
    config_get_bool WIFI_ENABLED main wifi_enabled 1
    config_get WIFI_USER main wifi_username ''
    config_get WIFI_PASS main wifi_password ''
    config_get WAN_SHARE main wan_share '90'
    case "$WAN_SHARE" in ''|*[!0-9]*) WAN_SHARE=90 ;; esac
    if [ "$WAN_SHARE" -lt 10 ]; then WAN_SHARE=10; fi
    if [ "$WAN_SHARE" -gt 90 ]; then WAN_SHARE=90; fi
    config_get SRV main server '10.255.255.222'
    config_get R1 main r1 '0'
    config_get R2 main r2 ''
    config_get R3 main r3 '0'
    config_get R6 main r6 '0'
    config_get WAN_DEV main wan_device 'wan'
    config_get WIFI_DEV main wifi_device 'phy1-sta0'
    config_get CPE_DEV main cpe_device 'usb0'
    config_get LAN_DEV main lan_device 'br-lan'
}

# ---------- 通用小工具 ----------
getv() {
    eval "printf '%s' \"\${$1}\""
}

setv() {
    eval "$1=\"\$2\""
}

uptime_sec() {
    local u
    read -r u _ < /proc/uptime 2>/dev/null
    u=${u%%.*}
    case "$u" in ''|*[!0-9]*) date +%s ;; *) printf '%s' "$u" ;; esac
}

date_num() {
    printf '%s' "$1" | tr -d '-'
}

link_label() {
    case "$1" in
        WAN) printf '%s' "有线校园网" ;;
        WIFI) printf '%s' "5G 中继校园网" ;;
        *) printf '%s' "$1" ;;
    esac
}

link_dev() {
    case "$1" in
        WAN) printf '%s' "$WAN_DEV" ;;
        WIFI) printf '%s' "$WIFI_DEV" ;;
        CPE) printf '%s' "$CPE_DEV" ;;
    esac
}

link_user() {
    case "$1" in
        WAN) printf '%s' "$USER" ;;
        WIFI) printf '%s' "$WIFI_USER" ;;
    esac
}

link_pass() {
    case "$1" in
        WAN) printf '%s' "$PASS" ;;
        WIFI) printf '%s' "$WIFI_PASS" ;;
    esac
}

# ---------- 网络地址 / 路由 ----------
get_if_ip() {
    ip -4 addr show dev "$1" 2>/dev/null | awk '$1=="inet" { split($2,a,"/"); print a[1]; exit }'
}

get_if_cidr() {
    # ip addr 是主机地址+掩码（例如 192.168.1.101/24），直连路由里才是网络前缀。
    ip -4 route show dev "$1" scope link 2>/dev/null | awk 'NR==1 { print $1; exit }'
}

get_if_gw() {
    # 不把本脚本自己加的 metric10 默认路由当成上游网关；网关变化时 netifd
    # 的新默认路由才是判断依据。
    ip -4 route show default 2>/dev/null | awk -v dev="$1" -v own="$ACTIVE_METRIC" '
        {
            via = "";
            found = 0;
            metric = "";
            for (i = 1; i <= NF; i++) {
                if ($i == "via") via = $(i+1);
                if ($i == "dev" && $(i+1) == dev) found = 1;
                if ($i == "metric") metric = $(i+1);
            }
            if (found && via != "" && metric != own) { print via; exit }
        }'
}

has_if_default() {
    ip -4 route show default 2>/dev/null | awk -v dev="$1" -v own="$ACTIVE_METRIC" '
        {
            found = 0;
            metric = "";
            for (i = 1; i <= NF; i++) {
                if ($i == "dev" && $(i+1) == dev) found = 1;
                if ($i == "metric") metric = $(i+1);
            }
            if (found && metric != own) seen = 1;
        }
        END { exit !seen }'
}

reset_link_state() {
    local L="$1" ip upnow
    ip=$(getv "${L}_IP")
    upnow=${UPNOW:-$(uptime_sec)}
    setv "${L}_ONLINE" 0
    setv "${L}_ACTIVE" 0
    setv "${L}_FAIL" 0
    setv "${L}_STREAK" 0
    setv "${L}_SINCE" 0
    setv "${L}_BACKOFF" "$LOGIN_FIRST"
    if [ -n "$ip" ]; then
        setv "${L}_NEXT" "$((upnow + LOGIN_FIRST))"
    else
        setv "${L}_NEXT" 0
    fi
    setv "${L}_KEY" ""
}

reset_all_link_state() {
    WAN_IP=""; WAN_GW=""; WAN_CIDR=""; WAN_KEY=""
    WAN_ONLINE=0; WAN_ACTIVE=0; WAN_FAIL=0; WAN_STREAK=0; WAN_SINCE=0; WAN_NEXT=0; WAN_BACKOFF=$LOGIN_FIRST
    WIFI_IP=""; WIFI_GW=""; WIFI_CIDR=""; WIFI_KEY=""
    WIFI_ONLINE=0; WIFI_ACTIVE=0; WIFI_FAIL=0; WIFI_STREAK=0; WIFI_SINCE=0; WIFI_NEXT=0; WIFI_BACKOFF=$LOGIN_FIRST
    CPE_IP=""; CPE_GW=""; CPE_CIDR=""; CPE_HAS_DEFAULT=0; CPE_KEY=""; CPE_ONLINE=0
    RULES_KEY=""
}

sync_one_table() {
    local L="$1" table="$2" dev="$3"
    local ip cidr gw hasd key oldkey
    ip=$(getv "${L}_IP")
    cidr=$(getv "${L}_CIDR")
    gw=$(getv "${L}_GW")
    hasd="0"
    [ "$L" = "CPE" ] && hasd=$(getv CPE_HAS_DEFAULT)
    if [ "$L" = "CPE" ]; then
        key="$ip|$cidr|$gw|$hasd"
    else
        key="$ip|$cidr|$gw"
    fi
    oldkey=$(getv "${L}_KEY")
    if [ "$key" != "$oldkey" ]; then
        ip route flush table "$table" 2>/dev/null
        setv "${L}_KEY" "$key"
    fi
    if [ -n "$ip" ] && [ -n "$cidr" ]; then
        ip route replace "$cidr" dev "$dev" table "$table" 2>/dev/null
        if [ -n "$gw" ]; then
            ip route replace default via "$gw" dev "$dev" table "$table" 2>/dev/null
        elif [ "$L" = "CPE" ] && [ "$hasd" = "1" ]; then
            ip route replace default dev "$dev" table "$table" 2>/dev/null
        fi
    fi
}

sync_links() {
    local newip newgw newcidr oldip cpehas

    newip=$(get_if_ip "$WAN_DEV")
    newgw=""; newcidr=""
    if [ -n "$newip" ]; then
        newgw=$(get_if_gw "$WAN_DEV")
        newcidr=$(get_if_cidr "$WAN_DEV")
    fi
    oldip=$(getv WAN_IP)
    setv WAN_IP "$newip"; setv WAN_GW "$newgw"; setv WAN_CIDR "$newcidr"
    if [ "$newip" != "$oldip" ]; then
        reset_link_state WAN
        [ "$SYNC_QUIET" = "1" ] || log "有线校园网（${WAN_DEV}）地址变化：${oldip:-无} -> ${newip:-无}"
    fi

    newip=$(get_if_ip "$WIFI_DEV")
    newgw=""; newcidr=""
    if [ -n "$newip" ]; then
        newgw=$(get_if_gw "$WIFI_DEV")
        newcidr=$(get_if_cidr "$WIFI_DEV")
    fi
    oldip=$(getv WIFI_IP)
    setv WIFI_IP "$newip"; setv WIFI_GW "$newgw"; setv WIFI_CIDR "$newcidr"
    if [ "$newip" != "$oldip" ]; then
        reset_link_state WIFI
        [ "$SYNC_QUIET" = "1" ] || log "5G 中继校园网（${WIFI_DEV}）地址变化：${oldip:-无} -> ${newip:-无}"
    fi

    newip=$(get_if_ip "$CPE_DEV")
    newgw=""; newcidr=""; cpehas=0
    if [ -n "$newip" ]; then
        newgw=$(get_if_gw "$CPE_DEV")
        newcidr=$(get_if_cidr "$CPE_DEV")
        if has_if_default "$CPE_DEV"; then cpehas=1; fi
    fi
    oldip=$(getv CPE_IP)
    setv CPE_IP "$newip"; setv CPE_GW "$newgw"; setv CPE_CIDR "$newcidr"; setv CPE_HAS_DEFAULT "$cpehas"
    if [ "$newip" != "$oldip" ]; then
        [ "$SYNC_QUIET" = "1" ] || log "CPE（${CPE_DEV}）地址变化：${oldip:-无} -> ${newip:-无}"
    fi

    sync_one_table WAN "$WAN_TABLE" "$WAN_DEV"
    sync_one_table WIFI "$WIFI_TABLE" "$WIFI_DEV"
    sync_one_table CPE "$CPE_TABLE" "$CPE_DEV"
    sync_probe_rules
}

remove_probe_rules() {
    local p
    for p in "$PREF_WAN_PROBE" "$PREF_WIFI_PROBE" "$PREF_CPE_PROBE" "$PREF_WAN_PORTAL" "$PREF_WIFI_PORTAL" 193 194; do
        while ip rule del pref "$p" 2>/dev/null; do :; done
    done
}

add_route_rules() {
    if [ -n "$WAN_IP" ]; then
        ip rule add pref "$PREF_WAN_PROBE" iif lo from "$WAN_IP" lookup "$WAN_TABLE" 2>/dev/null
    fi
    if [ -n "$WIFI_IP" ]; then
        ip rule add pref "$PREF_WIFI_PROBE" iif lo from "$WIFI_IP" lookup "$WIFI_TABLE" 2>/dev/null
    fi
    if [ -n "$CPE_IP" ]; then
        ip rule add pref "$PREF_CPE_PROBE" iif lo from "$CPE_IP" lookup "$CPE_TABLE" 2>/dev/null
    fi
}

# 本机源地址规则（iif lo + from IP）覆盖所有目的地，因此 HTTPS 探测的域名
# 换 CDN IP 也不受影响，认证网关也走自己的表；iif lo 保证只影响本机生成的包，
# 不碰局域网转发、dnsmasq 上游 DNS 或 DHCP 续租。195/196 是旧版认证专用规则，
# 不再创建，但 remove_probe_rules 仍会清理历史残留。
sync_probe_rules() {
    local key="$WAN_IP|$WIFI_IP|$CPE_IP"
    local expected=0 actual
    [ -n "$WAN_IP" ] && expected=$((expected + 1))
    [ -n "$WIFI_IP" ] && expected=$((expected + 1))
    [ -n "$CPE_IP" ] && expected=$((expected + 1))
    actual=$(ip rule show 2>/dev/null | grep -E "^(${PREF_WAN_PROBE}|${PREF_WIFI_PROBE}|${PREF_CPE_PROBE}):" | grep -c "iif lo")
    if [ "$key" = "$RULES_KEY" ] && [ "$actual" = "$expected" ]; then
        return 0
    fi
    remove_probe_rules
    RULES_KEY="$key"
    add_route_rules
}

flush_connections() {
    nft flush flowtable inet fw4 ft 2>/dev/null
    if [ -e /proc/net/nf_conntrack ]; then
        echo f > /proc/net/nf_conntrack 2>/dev/null
    fi
}

remove_mode_rules() {
    while ip rule del pref "$PREF_GUARD" 2>/dev/null; do :; done
    while ip rule del pref "$PREF_FWMARK" 2>/dev/null; do :; done
    nft delete table inet drcom_lb 2>/dev/null
}

clear_metric10_routes() {
    ip -4 route show default 2>/dev/null | awk -v m="$ACTIVE_METRIC" '
        {
            found = 0; via = ""; dev = "";
            for (i = 1; i <= NF; i++) {
                if ($i == "metric" && $(i+1) == m) found = 1;
                if ($i == "via") via = $(i+1);
                if ($i == "dev") dev = $(i+1);
            }
            if (found && dev != "") {
                if (via != "") print "default via " via " dev " dev " metric " m;
                else print "default dev " dev " metric " m;
            }
        }' | while read -r r; do ip route del $r 2>/dev/null; done
}

add_active_route() {
    local L="$1" dev gw
    dev=$(link_dev "$L")
    gw=$(getv "${L}_GW")
    case "$L" in
        CPE)
            if [ -n "$gw" ]; then
                ip route replace default via "$gw" dev "$dev" metric "$ACTIVE_METRIC" 2>/dev/null
            else
                ip route replace default dev "$dev" metric "$ACTIVE_METRIC" 2>/dev/null
            fi
            ;;
        *)
            [ -n "$gw" ] || return 1
            ip route replace default via "$gw" dev "$dev" metric "$ACTIVE_METRIC" 2>/dev/null
            ;;
    esac
}

install_bond_nft() {
    local wifi_share=$((100 - WAN_SHARE))
    nft -f - <<EOF
table inet drcom_lb {
    set skip_dst {
        type ipv4_addr
        flags interval
        elements = {
            0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
            169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24,
            192.88.99.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24,
            203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4
        }
    }
    chain mark_tcp {
        meta mark set jhash ip saddr . ip daddr . tcp sport . tcp dport mod 100
        meta mark < $wifi_share meta mark set 1 return
        meta mark set 0
    }
    chain mark_udp {
        meta mark set jhash ip saddr . ip daddr . udp sport . udp dport mod 100
        meta mark < $wifi_share meta mark set 1 return
        meta mark set 0
    }
    chain prerouting {
        type filter hook prerouting priority -145; policy accept;
        iifname "$LAN_DEV" ip daddr @skip_dst return
        iifname "$LAN_DEV" meta nfproto ipv4 meta l4proto tcp jump mark_tcp
        iifname "$LAN_DEV" meta nfproto ipv4 meta l4proto udp jump mark_udp
    }
}
EOF
}

bond_rule_ok() {
    nft list table inet drcom_lb >/dev/null 2>&1 || return 1
    ip rule show 2>/dev/null | grep -qE "^${PREF_FWMARK}:" || return 1
    ip rule show 2>/dev/null | grep -qE "^${PREF_GUARD}:" || return 1
    return 0
}

cpe_override_usable() {
    [ -n "$CPE_IP" ] && { [ -n "$CPE_GW" ] || [ "$CPE_HAS_DEFAULT" = "1" ]; }
}

desired_mode() {
    if [ "$WAN_ACTIVE" = "1" ] && [ "$WIFI_ACTIVE" = "1" ]; then
        echo bond
    elif [ "$WAN_ACTIVE" = "1" ]; then
        echo wan
    elif [ "$WIFI_ACTIVE" = "1" ]; then
        echo wifi
    elif [ "$CPE_ONLINE" = "1" ] && cpe_override_usable; then
        echo cpe
    else
        echo none
    fi
}

# 让默认出口与双线/单线/CPE 状态一致。只有模式改变（或规则丢失）才重建并清连接。
apply_mode() {
    local new old
    new=$(desired_mode)
    if [ "$new" = "$PATH_MODE" ]; then
        if [ "$new" = "bond" ] && ! bond_rule_ok; then
            log "检测到双线均衡规则丢失，正在重建"
            PATH_MODE=""
        else
            # IP 没变但上游网关变了时，main 表的 metric10 默认路由仍是旧网关。
            # 模式虽然没变，也要用本轮 sync_links 取到的最新网关重新核对。
            case "$new" in
                bond|wan) add_active_route WAN || log "刷新主表 metric10 出口路由失败，等待线路状态更新" ;;
                wifi) add_active_route WIFI || log "刷新主表 metric10 出口路由失败，等待线路状态更新" ;;
                cpe) add_active_route CPE || log "刷新主表 metric10 出口路由失败，等待线路状态更新" ;;
            esac
            return 0
        fi
    fi

    old="$PATH_MODE"
    remove_mode_rules
    clear_metric10_routes

    case "$new" in
        bond)
            ip rule add pref "$PREF_GUARD" to "$LAN_GUARD" lookup main 2>/dev/null
            ip rule add pref "$PREF_FWMARK" fwmark 0x1 lookup "$WIFI_TABLE" 2>/dev/null
            if install_bond_nft && bond_rule_ok; then
                add_active_route WAN
            else
                log "启用双线按连接负载均衡失败，降级为有线单线"
                remove_mode_rules
                new="wan"
                add_active_route WAN
            fi
            ;;
        wan)
            add_active_route WAN
            ;;
        wifi)
            add_active_route WIFI
            ;;
        cpe)
            add_active_route CPE
            ;;
        none)
            ;;
    esac

    PATH_MODE="$new"
    STATE="$new"
    STATE_SINCE=$(date +%s)
    if [ -n "$old" ] || [ "$new" != "none" ]; then
        flush_connections
    fi

    case "$new" in
        bond) note "双线校园网在线，已按连接比例分流（有线 ${WAN_SHARE}% / 5G 中继 $((100 - WAN_SHARE))%；${WAN_IP} / ${WIFI_IP}）" ;;
        wan) note "仅校园网有线在线，流量走有线校园网（${WAN_IP}）" ;;
        wifi) note "仅 5G 中继校园网在线，流量走无线校园网（${WIFI_IP}）" ;;
        cpe) note "两条校园网线路均不可用，已切换到 CPE" ;;
        none) note "两条校园网线路与 CPE 均不可用，等待网络恢复" ;;
    esac
}

cleanup_policy() {
    local had=0 rules p t
    rules=$(ip rule show 2>/dev/null | grep -cE "^(${PREF_GUARD}|${PREF_FWMARK}|${PREF_WAN_PROBE}|${PREF_WIFI_PROBE}|${PREF_CPE_PROBE}|${PREF_WAN_PORTAL}|${PREF_WIFI_PORTAL}|193|194):")
    if [ "${rules:-0}" -gt 0 ] 2>/dev/null; then
        had=1
    fi
    if ip route show default 2>/dev/null | grep -q "metric ${ACTIVE_METRIC}"; then
        had=1
    fi
    if nft list table inet drcom_lb >/dev/null 2>&1; then
        had=1
    fi

    for p in "$PREF_GUARD" "$PREF_FWMARK" "$PREF_WAN_PROBE" "$PREF_WIFI_PROBE" "$PREF_CPE_PROBE" "$PREF_WAN_PORTAL" "$PREF_WIFI_PORTAL" 193 194; do
        while ip rule del pref "$p" 2>/dev/null; do :; done
    done
    nft delete table inet drcom_lb 2>/dev/null
    clear_metric10_routes
    for t in "$WAN_TABLE" "$WIFI_TABLE" "$CPE_TABLE"; do
        ip route flush table "$t" 2>/dev/null
    done
    RULES_KEY=""
    WAN_KEY=""; WIFI_KEY=""; CPE_KEY=""
    PATH_MODE=""
    if [ "$had" = "1" ]; then
        flush_connections
    fi
}

# ---------- 健康检查（轻量 HTTP 优先，HTTPS 兜底） ----------
# 正常在线时只用 HTTP：小米 generate_204（204+空响应）和百度 robots.txt（200+签名）。
# HTTP 失败时再按顺序回退到 HTTPS，校验证书，任一返回预期响应即算在线：
#   阿里云 robots.txt -> 200 + User-agent:
#   小米 generate_204 -> 204 + 空响应体
#   百度 robots.txt -> 200 + Baiduspider
# HTTPS 校验证书；轻量 HTTP 也严格校验 204/空响应和正文签名，门户劫持页不会
# 通过。每个请求用 --interface 绑定源地址，配合 iif lo + from IP 的规则固定
# 走自己的表。2026-12-23 在 UA2F 修复后三路 HTTP 探测均实测成功。
# DNS 解析失败（curl rc=6）或三个域名目标都未成功时，用不经 DNS 的
# https://223.5.5.5/resolve?name=www.aliyun.com&type=A（200 且含 "Status":0）兜底。
probe_url() {
    local src="$1" url="$2" hdr="$3" body="$4" want="$5" marker="$6" code rc body_len
    : > "$hdr"
    : > "$body"
    code=$(curl -sS -m "$CHECK_TIMEOUT" --interface "$src" \
        -D "$hdr" -o "$body" -w '%{http_code}' "$url" 2>/dev/null)
    rc=$?
    PROBE_LAST_RC=$rc
    [ "$code" = "$want" ] || return 1
    if [ -n "$marker" ]; then
        grep -q "$marker" "$body" 2>/dev/null || return 1
    else
        body_len=$(wc -c < "$body" 2>/dev/null | tr -d ' ')
        [ "$body_len" = "0" ] || return 1
    fi
    return 0
}

# 三路各自调用 http_ok（并发），同一路内部是回退顺序：通常第一个 HTTP 204
# 就成功，不进入 HTTPS 分支。只有轻量 HTTP 目标都失败才试后续 HTTPS 目标；
# 若域名解析直接失败（例如默认路由在未认证线路导致 dnsmasq 不可用），
# 会提前使用不经 DNS 的 223.5.5.5 HTTPS 端点兜底。
http_ok() {
    local src="$1" tag="${2:-default}" dir tried_ip=0
    dir="/tmp/drcom_http.${tag}.$$"
    rm -rf "$dir"
    mkdir -p "$dir" || return 1
    PROBE_LAST_RC=0
    # 轻量探针：这两项在本校实测均可用，CPU 约 0.02–0.04s（HTTPS 需 0.7–1.1s）。
    # 仍校验状态码/正文；门户劫持页不会通过，失败后再走完整 HTTPS 备用链。
    if probe_url "$src" "http://connect.rom.miui.com/generate_204" "$dir/a.hdr" "$dir/a.body" 204 ""; then
        rm -rf "$dir"
        return 0
    fi
    if probe_url "$src" "http://www.baidu.com/robots.txt" "$dir/a.hdr" "$dir/a.body" 200 "Baiduspider"; then
        rm -rf "$dir"
        return 0
    fi
    if probe_url "$src" "https://www.aliyun.com/robots.txt" "$dir/a.hdr" "$dir/a.body" 200 "User-agent:"; then
        rm -rf "$dir"
        return 0
    fi
    if [ "${PROBE_LAST_RC:-0}" -eq 6 ]; then
        tried_ip=1
        if probe_url "$src" "https://223.5.5.5/resolve?name=www.aliyun.com&type=A" "$dir/a.hdr" "$dir/a.body" 200 '"Status":0'; then
            rm -rf "$dir"
            return 0
        fi
    fi
    if probe_url "$src" "https://connect.rom.miui.com/generate_204" "$dir/a.hdr" "$dir/a.body" 204 "" \
        || probe_url "$src" "https://www.baidu.com/robots.txt" "$dir/a.hdr" "$dir/a.body" 200 "Baiduspider"; then
        rm -rf "$dir"
        return 0
    fi
    if [ "$tried_ip" -eq 0 ] && probe_url "$src" "https://223.5.5.5/resolve?name=www.aliyun.com&type=A" "$dir/a.hdr" "$dir/a.body" 200 '"Status":0'; then
        rm -rf "$dir"
        return 0
    fi
    rm -rf "$dir"
    return 1
}

# 一轮同时探测三路（三路并行，每路内部依次回退）。结果放在此时进程独占的
# 临时目录。
probe_all_links() {
    local dir="/tmp/drcom_round.$$" pids="" p
    rm -rf "$dir"
    mkdir -p "$dir" || return 1

    if [ -n "$WAN_IP" ]; then
        ( if http_ok "$WAN_IP" wan; then echo 1 > "$dir/wan"; else echo 0 > "$dir/wan"; fi ) &
        pids="$pids $!"
    fi
    if [ "$WIFI_ENABLED" = "1" ] && [ -n "$WIFI_IP" ]; then
        ( if http_ok "$WIFI_IP" wifi; then echo 1 > "$dir/wifi"; else echo 0 > "$dir/wifi"; fi ) &
        pids="$pids $!"
    fi
    if [ -n "$CPE_IP" ]; then
        ( if http_ok "$CPE_IP" cpe; then echo 1 > "$dir/cpe"; else echo 0 > "$dir/cpe"; fi ) &
        pids="$pids $!"
    fi
    for p in $pids; do
        wait "$p"
        if [ "$STOP" -ne 0 ]; then
            for p in $pids; do kill "$p" 2>/dev/null; done
            wait 2>/dev/null
            rm -rf "$dir"
            return 1
        fi
    done

    WAN_ONLINE=0
    [ "$(cat "$dir/wan" 2>/dev/null)" = "1" ] && WAN_ONLINE=1
    WIFI_ONLINE=0
    [ "$(cat "$dir/wifi" 2>/dev/null)" = "1" ] && WIFI_ONLINE=1
    CPE_ONLINE=0
    [ "$(cat "$dir/cpe" 2>/dev/null)" = "1" ] && CPE_ONLINE=1
    rm -rf "$dir"
    return 0
}

# ---------- 认证 ----------
portal_login() {
    local src="$1" user="$2" pass="$3" link="${4:-WAN}" ua term_type r6 v
    v=$(date +%s | tail -c 5)
    ua="$HTTP_UA"
    term_type=1
    r6="$R6"
    set --
    # 手机真实抓包（2026-12-23）：门户登录仍是 /drcom/login。
    # 5G 中继按手机发 Android UA、terminal_type=2、R6=1，并带 Via 的
    # X-Requested-With / Referer；WAN 保持原有桌面 PC 请求，不做伪装。
    if [ "$link" = "WIFI" ]; then
        ua="$MOBILE_UA"
        term_type=2
        r6=1
        set -- -e "http://${SRV}/" -H "X-Requested-With: mark.via"
    fi
    # 密码只经管道从标准输入交给 curl（upass@-），不出现在进程命令行。
    printf '%s' "$pass" | curl -sS --connect-timeout 3 -m 10 --interface "$src" -A "$ua" "$@" -G \
        --data-urlencode "callback=dr1003" \
        --data-urlencode "DDDDD=${user}" \
        --data-urlencode "upass@-" \
        --data-urlencode "0MKKey=123456" \
        --data-urlencode "R1=$R1" \
        --data-urlencode "R2=$R2" \
        --data-urlencode "R3=$R3" \
        --data-urlencode "R6=$r6" \
        --data-urlencode "para=00" \
        --data-urlencode "v6ip=" \
        --data-urlencode "terminal_type=$term_type" \
        --data-urlencode "lang=zh-cn" \
        --data-urlencode "jsVersion=4.1.3" \
        --data-urlencode "v=$v" \
        --data-urlencode "lang=zh" \
        "http://${SRV}/drcom/login" 2>/dev/null
}

portal_logout() {
    local src="$1" user="$2" pass="$3" v
    v=$(date +%s | tail -c 5)
    printf '%s' "$pass" | curl -sS --connect-timeout 3 -m 5 --interface "$src" -A "$HTTP_UA" -G \
        --data-urlencode "callback=dr1003" \
        --data-urlencode "DDDDD=${user}" \
        --data-urlencode "upass@-" \
        --data-urlencode "0MKKey=123456" \
        --data-urlencode "v=$v" \
        --data-urlencode "lang=zh" \
        "http://${SRV}/drcom/logout" >/dev/null 2>&1
}

freeze_sec() {
    printf '%s' "$1" | sed -n 's/.*[^0-9]\([0-9]\{1,4\}\) *s.*/\1/p' | head -1
}

safe_response() {
    printf '%s' "$1" | tr '\r\n' '  ' | cut -c1-240
}

verify_online() {
    local src="$1" i=0
    while [ "$i" -lt 3 ]; do
        [ "$STOP" -ne 0 ] && return 1
        i=$((i + 1))
        sleep 1 &
        wait $!
        [ "$STOP" -ne 0 ] && return 1
        if http_ok "$src" verify; then
            return 0
        fi
    done
    return 1
}

schedule_backoff() {
    local L="$1" b upnow
    b=$(getv "${L}_BACKOFF")
    b=$((b * 2))
    if [ "$b" -gt "$LOGIN_MAX" ] || [ "$b" -le 0 ] 2>/dev/null; then
        b=$LOGIN_MAX
    fi
    upnow=$(uptime_sec)
    setv "${L}_BACKOFF" "$b"
    setv "${L}_NEXT" "$((upnow + b))"
}

# 调用前已确认该路探测失败。返回 0 表示接口返回成功且联网验证通过。
attempt_login() {
    local L="$1" label upnow ip acct pass rc res f safe wait_s

    label=$(link_label "$L")
    upnow=$(uptime_sec)
    acct=$(link_user "$L")
    pass=$(link_pass "$L")
    ip=$(getv "${L}_IP")

    if [ -z "$acct" ] || [ -z "$pass" ]; then
        log "${label}：未配置账号或密码，跳过登录"
        setv "${L}_NEXT" "$((upnow + 60))"
        return 1
    fi
    if [ -z "$ip" ]; then
        log "${label}：登录跳过，没有 IPv4 地址"
        setv "${L}_NEXT" "$((upnow + 15))"
        return 1
    fi
    # 不先用 ping 探网关：很多校园网关不回 ICMP。是否可达直接由下面的
    # HTTP 认证请求判断，失败会按 curl 退出码进入退避。
    log "${label}：尝试登录（账号 ${acct}）"
    res=$(portal_login "$ip" "$acct" "$pass" "$L")
    rc=$?
    NOW=$(date +%s)
    UPNOW=$(uptime_sec)
    if [ "$rc" -ne 0 ]; then
        note "${label} 登录请求失败（curl 退出码 ${rc}）"
        schedule_backoff "$L"
        return 1
    fi

    case "$res" in
        *'"result":1'*)
            log "${label} 登录接口返回成功，开始联网验证"
            if verify_online "$ip"; then
                upnow=$(uptime_sec)
                UPNOW=$upnow
                note "${label} 重新登录成功，等待稳定后加入"
                setv "${L}_ONLINE" 1
                setv "${L}_BACKOFF" "$LOGIN_FIRST"
                setv "${L}_NEXT" 0
                setv "${L}_STREAK" 1
                setv "${L}_SINCE" "$upnow"
                return 0
            fi
            note "${label} 登录接口返回成功，但联网验证失败"
            schedule_backoff "$L"
            return 1
            ;;
        *'Error code: 205'*)
            note "${label} 认证网关返回 205 忙，等待 ${COOL_205} 秒后再试"
            setv "${L}_BACKOFF" "$COOL_205"
            setv "${L}_NEXT" "$((UPNOW + COOL_205))"
            return 1
            ;;
        *'"result":0'*)
            f=$(freeze_sec "$res")
            safe=$(safe_response "$res")
            log "${label} 登录失败：${safe}"
            if [ -n "$f" ] && [ "$f" -gt 0 ] 2>/dev/null; then
                wait_s=$((f + 15))
                if [ "$wait_s" -gt 300 ]; then
                    wait_s=300
                fi
                note "${label} 账号冻结，等待 ${wait_s} 秒后再试"
                setv "${L}_BACKOFF" "$LOGIN_FIRST"
                setv "${L}_NEXT" "$((UPNOW + wait_s))"
            else
                note "${label} 登录失败（返回 result:0，无冻结时间）"
                schedule_backoff "$L"
            fi
            return 1
            ;;
        *)
            safe=$(safe_response "$res")
            log "${label} 无法识别的登录响应：${safe}"
            note "${label} 登录响应异常，稍后重试"
            schedule_backoff "$L"
            return 1
            ;;
    esac
}

# ---------- 流量统计 ----------
read_net_bytes() {
    local f="/sys/class/net/$1/statistics/$2"
    [ -r "$f" ] && cat "$f" 2>/dev/null
}

traffic_save() {
    [ "$TR_LOADED" = "1" ] || return 0
    local now="${1:-$(date +%s)}"
    local upnow="${UPNOW:-$(uptime_sec)}"
    local tmp="${TRAFFIC_FILE}.$$"
    {
        echo "TR_SINCE=$TR_SINCE"
        echo "TR_DAY=$TR_DAY"
        echo "TR_MONTH=$TR_MONTH"
        echo "TR_TOT_WAN_RX=$TR_TOT_WAN_RX"
        echo "TR_TOT_WAN_TX=$TR_TOT_WAN_TX"
        echo "TR_TOT_WIFI_RX=$TR_TOT_WIFI_RX"
        echo "TR_TOT_WIFI_TX=$TR_TOT_WIFI_TX"
        echo "TR_TOT_CPE_RX=$TR_TOT_CPE_RX"
        echo "TR_TOT_CPE_TX=$TR_TOT_CPE_TX"
        echo "TR_DAY_WAN_RX=$TR_DAY_WAN_RX"
        echo "TR_DAY_WAN_TX=$TR_DAY_WAN_TX"
        echo "TR_DAY_WIFI_RX=$TR_DAY_WIFI_RX"
        echo "TR_DAY_WIFI_TX=$TR_DAY_WIFI_TX"
        echo "TR_DAY_CPE_RX=$TR_DAY_CPE_RX"
        echo "TR_DAY_CPE_TX=$TR_DAY_CPE_TX"
        echo "TR_MONTH_WAN_RX=$TR_MONTH_WAN_RX"
        echo "TR_MONTH_WAN_TX=$TR_MONTH_WAN_TX"
        echo "TR_MONTH_WIFI_RX=$TR_MONTH_WIFI_RX"
        echo "TR_MONTH_WIFI_TX=$TR_MONTH_WIFI_TX"
        echo "TR_MONTH_CPE_RX=$TR_MONTH_CPE_RX"
        echo "TR_MONTH_CPE_TX=$TR_MONTH_CPE_TX"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null
    mv "$tmp" "$TRAFFIC_FILE" || { rm -f "$tmp"; return 1; }
    TR_LAST_SAVE=$now
    TR_LAST_SAVE_UP=$upnow
    TR_DIRTY=0
}

traffic_load() {
    local d m d_num old_d_num m_num old_m_num need_save=0
    if [ -f "$TRAFFIC_FILE" ]; then
        . "$TRAFFIC_FILE" 2>/dev/null
    else
        need_save=1
    fi
    NOW=${NOW:-$(date +%s)}
    UPNOW=${UPNOW:-$(uptime_sec)}
    if ! [ "${TR_SINCE:-0}" -gt 0 ] 2>/dev/null; then
        TR_SINCE=$NOW
        need_save=1
    fi
    TR_TOT_WAN_RX=${TR_TOT_WAN_RX:-0}
    TR_TOT_WAN_TX=${TR_TOT_WAN_TX:-0}
    TR_TOT_WIFI_RX=${TR_TOT_WIFI_RX:-0}
    TR_TOT_WIFI_TX=${TR_TOT_WIFI_TX:-0}
    TR_TOT_CPE_RX=${TR_TOT_CPE_RX:-0}
    TR_TOT_CPE_TX=${TR_TOT_CPE_TX:-0}
    TR_DAY_WAN_RX=${TR_DAY_WAN_RX:-0}
    TR_DAY_WAN_TX=${TR_DAY_WAN_TX:-0}
    TR_DAY_WIFI_RX=${TR_DAY_WIFI_RX:-0}
    TR_DAY_WIFI_TX=${TR_DAY_WIFI_TX:-0}
    TR_DAY_CPE_RX=${TR_DAY_CPE_RX:-0}
    TR_DAY_CPE_TX=${TR_DAY_CPE_TX:-0}
    TR_MONTH_WAN_RX=${TR_MONTH_WAN_RX:-0}
    TR_MONTH_WAN_TX=${TR_MONTH_WAN_TX:-0}
    TR_MONTH_WIFI_RX=${TR_MONTH_WIFI_RX:-0}
    TR_MONTH_WIFI_TX=${TR_MONTH_WIFI_TX:-0}
    TR_MONTH_CPE_RX=${TR_MONTH_CPE_RX:-0}
    TR_MONTH_CPE_TX=${TR_MONTH_CPE_TX:-0}

    d=$(date +%Y-%m-%d)
    m="${d%-*}"
    d_num=$(date_num "$d")
    old_d_num=$(date_num "${TR_DAY:-0}")
    m_num=$(date_num "$m")
    old_m_num=$(date_num "${TR_MONTH:-0}")

    # 无 RTC 路由器开机未完成 NTP 校时前，系统日期可能早于已保存的 TR_DAY/TR_MONTH；
    # 仅在当前日期推进到新一天/新月（或首次初始化）时才清零周期统计，避免误清空数据。
    if [ -z "$TR_DAY" ] || [ "${d_num:-0}" -gt "${old_d_num:-0}" ] 2>/dev/null; then
        TR_DAY="$d"
        TR_DAY_WAN_RX=0
        TR_DAY_WAN_TX=0
        TR_DAY_WIFI_RX=0
        TR_DAY_WIFI_TX=0
        TR_DAY_CPE_RX=0
        TR_DAY_CPE_TX=0
        need_save=1
    fi
    if [ -z "$TR_MONTH" ] || [ "${m_num:-0}" -gt "${old_m_num:-0}" ] 2>/dev/null; then
        TR_MONTH="$m"
        TR_MONTH_WAN_RX=0
        TR_MONTH_WAN_TX=0
        TR_MONTH_WIFI_RX=0
        TR_MONTH_WIFI_TX=0
        TR_MONTH_CPE_RX=0
        TR_MONTH_CPE_TX=0
        need_save=1
    fi
    # 以启动时网卡原始计数为基线，之后只累计增量；网卡重枚举计数归零时
    # 把新当前值当本轮新增，不重复累计之前的量。
    RT_WAN_RX=$(read_net_bytes "$WAN_DEV" rx_bytes)
    RT_WAN_TX=$(read_net_bytes "$WAN_DEV" tx_bytes)
    RT_WIFI_RX=$(read_net_bytes "$WIFI_DEV" rx_bytes)
    RT_WIFI_TX=$(read_net_bytes "$WIFI_DEV" tx_bytes)
    RT_CPE_RX=$(read_net_bytes "$CPE_DEV" rx_bytes)
    RT_CPE_TX=$(read_net_bytes "$CPE_DEV" tx_bytes)
    TR_LOADED=1
    TR_DIRTY=0
    TR_LAST_SAVE=$NOW
    TR_LAST_SAVE_UP=$UPNOW
    [ "$need_save" = "1" ] && traffic_save "$NOW"
}

traffic_update() {
    local now upnow d m d_num old_d_num m_num old_m_num cur delta
    [ "$TR_LOADED" = "1" ] || return 0
    now=${NOW:-$(date +%s)}
    upnow=${UPNOW:-$(uptime_sec)}
    if [ "${TR_SINCE:-0}" -lt 1577836800 ] 2>/dev/null && [ "$now" -ge 1577836800 ] 2>/dev/null; then
        TR_SINCE=$now
        TR_DIRTY=1
    fi
    d=$(date +%Y-%m-%d)
    m="${d%-*}"
    d_num=$(date_num "$d")
    old_d_num=$(date_num "${TR_DAY:-0}")
    m_num=$(date_num "$m")
    old_m_num=$(date_num "${TR_MONTH:-0}")
    if [ -z "$TR_DAY" ] || [ "${d_num:-0}" -gt "${old_d_num:-0}" ] 2>/dev/null; then
        TR_DAY="$d"
        TR_DAY_WAN_RX=0
        TR_DAY_WAN_TX=0
        TR_DAY_WIFI_RX=0
        TR_DAY_WIFI_TX=0
        TR_DAY_CPE_RX=0
        TR_DAY_CPE_TX=0
        TR_DIRTY=1
    fi
    if [ -z "$TR_MONTH" ] || [ "${m_num:-0}" -gt "${old_m_num:-0}" ] 2>/dev/null; then
        TR_MONTH="$m"
        TR_MONTH_WAN_RX=0
        TR_MONTH_WAN_TX=0
        TR_MONTH_WIFI_RX=0
        TR_MONTH_WIFI_TX=0
        TR_MONTH_CPE_RX=0
        TR_MONTH_CPE_TX=0
        TR_DIRTY=1
    fi

    cur=$(read_net_bytes "$WAN_DEV" rx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_WAN_RX" ] || [ "$cur" -lt "$RT_WAN_RX" ]; then delta=$cur; else delta=$((cur - RT_WAN_RX)); fi
        RT_WAN_RX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_WAN_RX=$((TR_TOT_WAN_RX + delta))
            TR_DAY_WAN_RX=$((TR_DAY_WAN_RX + delta))
            TR_MONTH_WAN_RX=$((TR_MONTH_WAN_RX + delta))
            TR_DIRTY=1
        fi
    fi
    cur=$(read_net_bytes "$WAN_DEV" tx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_WAN_TX" ] || [ "$cur" -lt "$RT_WAN_TX" ]; then delta=$cur; else delta=$((cur - RT_WAN_TX)); fi
        RT_WAN_TX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_WAN_TX=$((TR_TOT_WAN_TX + delta))
            TR_DAY_WAN_TX=$((TR_DAY_WAN_TX + delta))
            TR_MONTH_WAN_TX=$((TR_MONTH_WAN_TX + delta))
            TR_DIRTY=1
        fi
    fi

    cur=$(read_net_bytes "$WIFI_DEV" rx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_WIFI_RX" ] || [ "$cur" -lt "$RT_WIFI_RX" ]; then delta=$cur; else delta=$((cur - RT_WIFI_RX)); fi
        RT_WIFI_RX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_WIFI_RX=$((TR_TOT_WIFI_RX + delta))
            TR_DAY_WIFI_RX=$((TR_DAY_WIFI_RX + delta))
            TR_MONTH_WIFI_RX=$((TR_MONTH_WIFI_RX + delta))
            TR_DIRTY=1
        fi
    fi
    cur=$(read_net_bytes "$WIFI_DEV" tx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_WIFI_TX" ] || [ "$cur" -lt "$RT_WIFI_TX" ]; then delta=$cur; else delta=$((cur - RT_WIFI_TX)); fi
        RT_WIFI_TX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_WIFI_TX=$((TR_TOT_WIFI_TX + delta))
            TR_DAY_WIFI_TX=$((TR_DAY_WIFI_TX + delta))
            TR_MONTH_WIFI_TX=$((TR_MONTH_WIFI_TX + delta))
            TR_DIRTY=1
        fi
    fi

    cur=$(read_net_bytes "$CPE_DEV" rx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_CPE_RX" ] || [ "$cur" -lt "$RT_CPE_RX" ]; then delta=$cur; else delta=$((cur - RT_CPE_RX)); fi
        RT_CPE_RX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_CPE_RX=$((TR_TOT_CPE_RX + delta))
            TR_DAY_CPE_RX=$((TR_DAY_CPE_RX + delta))
            TR_MONTH_CPE_RX=$((TR_MONTH_CPE_RX + delta))
            TR_DIRTY=1
        fi
    fi
    cur=$(read_net_bytes "$CPE_DEV" tx_bytes)
    if [ -n "$cur" ]; then
        if [ -z "$RT_CPE_TX" ] || [ "$cur" -lt "$RT_CPE_TX" ]; then delta=$cur; else delta=$((cur - RT_CPE_TX)); fi
        RT_CPE_TX=$cur
        if [ "$delta" -gt 0 ]; then
            TR_TOT_CPE_TX=$((TR_TOT_CPE_TX + delta))
            TR_DAY_CPE_TX=$((TR_DAY_CPE_TX + delta))
            TR_MONTH_CPE_TX=$((TR_MONTH_CPE_TX + delta))
            TR_DIRTY=1
        fi
    fi

    if [ "$TR_DIRTY" = "1" ] && [ $((upnow - TR_LAST_SAVE_UP)) -ge "$TRAFFIC_SAVE_INTERVAL" ]; then
        traffic_save "$now"
    fi
}

# ---------- 状态 / 单实例锁 ----------
write_status() {
    local tmp="${STATUS_FILE}.$$"
    local esc cls=0 nextlogin=0 nextlogin_in=0 cip=""
    local upnow wan_rem=0 wifi_rem=0 wan_next_ts=0 wifi_next_ts=0 has_next=0
    local c_tot_rx c_tot_tx c_day_rx c_day_tx c_mon_rx c_mon_tx

    NOW=${NOW:-$(date +%s)}
    upnow=${UPNOW:-$(uptime_sec)}
    esc=$(printf '%s' "$LAST_EVENT" | sed 's/\\/\\\\/g; s/"/\\"/g')
    if [ "$WAN_ACTIVE" = "1" ] || [ "$WIFI_ACTIVE" = "1" ]; then cls=1; fi
    if [ "$WAN_ACTIVE" = "1" ]; then
        cip="$WAN_IP"
    elif [ "$WIFI_ACTIVE" = "1" ]; then
        cip="$WIFI_IP"
    fi

    if [ "${WAN_NEXT:-0}" -gt 0 ] 2>/dev/null; then
        wan_rem=$((WAN_NEXT - upnow))
        [ "$wan_rem" -lt 0 ] && wan_rem=0
        wan_next_ts=$((NOW + wan_rem))
    fi
    if [ "${WIFI_NEXT:-0}" -gt 0 ] 2>/dev/null; then
        wifi_rem=$((WIFI_NEXT - upnow))
        [ "$wifi_rem" -lt 0 ] && wifi_rem=0
        wifi_next_ts=$((NOW + wifi_rem))
    fi

    if [ "$WAN_ACTIVE" != "1" ] && [ "${WAN_ONLINE:-0}" = "0" ] && [ "$wan_next_ts" -gt 0 ]; then
        has_next=1
        nextlogin_in=$wan_rem
        nextlogin=$wan_next_ts
    fi
    if [ "$WIFI_ENABLED" = "1" ] && [ "$WIFI_ACTIVE" != "1" ] && [ "${WIFI_ONLINE:-0}" = "0" ] && [ "$wifi_next_ts" -gt 0 ]; then
        if [ "$has_next" = "0" ] || [ "$wifi_rem" -lt "$nextlogin_in" ]; then
            has_next=1
            nextlogin_in=$wifi_rem
            nextlogin=$wifi_next_ts
        fi
    fi
    c_tot_rx=$((TR_TOT_WAN_RX + TR_TOT_WIFI_RX))
    c_tot_tx=$((TR_TOT_WAN_TX + TR_TOT_WIFI_TX))
    c_day_rx=$((TR_DAY_WAN_RX + TR_DAY_WIFI_RX))
    c_day_tx=$((TR_DAY_WAN_TX + TR_DAY_WIFI_TX))
    c_mon_rx=$((TR_MONTH_WAN_RX + TR_MONTH_WIFI_RX))
    c_mon_tx=$((TR_MONTH_WAN_TX + TR_MONTH_WIFI_TX))

    cat > "$tmp" <<EOF
{
  "state": "$STATE",
  "mode": "$PATH_MODE",
  "since": ${STATE_SINCE:-0},
  "updated": ${NOW:-0},
  "campus_online": ${cls:-0},
  "cpe_online": ${CPE_ONLINE:-0},
  "wifi_enabled": ${WIFI_ENABLED:-1},
  "wan_share": ${WAN_SHARE:-90},
  "campus_ip": "$cip",
  "cpe_ip": "$CPE_IP",
  "next_login": ${nextlogin:-0},
  "next_login_in": ${nextlogin_in:-0},
  "last_event": "$esc",
  "links": {
    "wan": {"online": ${WAN_ONLINE:-0}, "active": ${WAN_ACTIVE:-0}, "ip": "$WAN_IP", "dev": "$WAN_DEV", "next_login": ${wan_next_ts:-0}, "backoff": ${WAN_BACKOFF:-0}},
    "wifi": {"online": ${WIFI_ONLINE:-0}, "active": ${WIFI_ACTIVE:-0}, "ip": "$WIFI_IP", "dev": "$WIFI_DEV", "next_login": ${wifi_next_ts:-0}, "backoff": ${WIFI_BACKOFF:-0}},
    "cpe": {"online": ${CPE_ONLINE:-0}, "ip": "$CPE_IP", "dev": "$CPE_DEV"}
  },
  "traffic": {
    "since": ${TR_SINCE:-0},
    "day": "${TR_DAY:-}",
    "month": "${TR_MONTH:-}",
    "campus": {
      "rx": ${c_tot_rx:-0}, "tx": ${c_tot_tx:-0},
      "day_rx": ${c_day_rx:-0}, "day_tx": ${c_day_tx:-0},
      "month_rx": ${c_mon_rx:-0}, "month_tx": ${c_mon_tx:-0}
    },
    "wan": {
      "rx": ${TR_TOT_WAN_RX:-0}, "tx": ${TR_TOT_WAN_TX:-0},
      "day_rx": ${TR_DAY_WAN_RX:-0}, "day_tx": ${TR_DAY_WAN_TX:-0},
      "month_rx": ${TR_MONTH_WAN_RX:-0}, "month_tx": ${TR_MONTH_WAN_TX:-0}
    },
    "wifi": {
      "rx": ${TR_TOT_WIFI_RX:-0}, "tx": ${TR_TOT_WIFI_TX:-0},
      "day_rx": ${TR_DAY_WIFI_RX:-0}, "day_tx": ${TR_DAY_WIFI_TX:-0},
      "month_rx": ${TR_MONTH_WIFI_RX:-0}, "month_tx": ${TR_MONTH_WIFI_TX:-0}
    },
    "cpe": {
      "rx": ${TR_TOT_CPE_RX:-0}, "tx": ${TR_TOT_CPE_TX:-0},
      "day_rx": ${TR_DAY_CPE_RX:-0}, "day_tx": ${TR_DAY_CPE_TX:-0},
      "month_rx": ${TR_MONTH_CPE_RX:-0}, "month_tx": ${TR_MONTH_CPE_TX:-0}
    }
  }
}
EOF
    mv "$tmp" "$STATUS_FILE" 2>/dev/null
}

acquire_lock() {
    local i=0 oldpid
    while [ "$i" -lt 8 ]; do
        if mkdir "$LOCK" 2>/dev/null; then
            echo $$ > "$LOCK/pid"
            return 0
        fi
        oldpid=$(cat "$LOCK/pid" 2>/dev/null)
        if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
            && grep -q drcom "/proc/$oldpid/cmdline" 2>/dev/null; then
            i=$((i + 1))
            sleep 1
            continue
        fi
        rm -rf "$LOCK"
        i=$((i + 1))
        sleep 1
    done
    return 1
}

teardown() {
    traffic_save "$(date +%s)" 2>/dev/null
    cleanup_policy
    rm -rf "/tmp/drcom_round.$$" /tmp/drcom_http.*.$$ 2>/dev/null
    rm -rf "$LOCK"
}

# ---------- 单路状态更新 ----------
update_link_state() {
    local L="$1" label active online fail streak since upnow elapsed
    label=$(link_label "$L")
    active=$(getv "${L}_ACTIVE")
    online=$(getv "${L}_ONLINE")
    upnow=${UPNOW:-$(uptime_sec)}

    if [ "$active" = "1" ]; then
        if [ "$online" = "1" ]; then
            setv "${L}_FAIL" 0
            setv "${L}_STREAK" 0
            setv "${L}_SINCE" 0
        else
            fail=$(getv "${L}_FAIL")
            fail=$((fail + 1))
            setv "${L}_FAIL" "$fail"
            if [ "$fail" -ge "$FAIL_LIMIT" ]; then
                log "${label} 连续 ${fail} 次探测失败，移出负载均衡"
                setv "${L}_ACTIVE" 0
                setv "${L}_ONLINE" 0
                setv "${L}_FAIL" 0
                setv "${L}_STREAK" 0
                setv "${L}_SINCE" 0
                setv "${L}_BACKOFF" "$LOGIN_FIRST"
                setv "${L}_NEXT" "$((upnow + LOGIN_FIRST))"
            fi
        fi
    else
        if [ "$online" = "1" ]; then
            setv "${L}_FAIL" 0
            streak=$(getv "${L}_STREAK")
            streak=$((streak + 1))
            setv "${L}_STREAK" "$streak"
            since=$(getv "${L}_SINCE")
            if [ "$since" = "0" ]; then
                since=$upnow
                setv "${L}_SINCE" "$since"
            fi
            elapsed=$((upnow - since))
            if [ "$streak" -ge "$RECOVER_LIMIT" ] && [ "$elapsed" -ge "$RECOVER_HOLD" ]; then
                log "${label} 已稳定在线（连续 ${streak} 次，约 ${elapsed} 秒），重新加入"
                setv "${L}_ACTIVE" 1
                setv "${L}_FAIL" 0
                setv "${L}_STREAK" 0
                setv "${L}_SINCE" 0
                setv "${L}_NEXT" 0
                setv "${L}_BACKOFF" "$LOGIN_FIRST"
            fi
        else
            setv "${L}_STREAK" 0
            setv "${L}_SINCE" 0
            setv "${L}_FAIL" 0
        fi
    fi
}

# ---------- 主循环 ----------
run_daemon() {
    load_config
    if [ "$ENABLED" != "1" ]; then
        log "配置中 enabled 不是 1，直接退出"
        return 0
    fi

    STOP=0
    acquire_lock || { log "已有 drcom 实例在运行，退出"; return 0; }
    trap 'teardown' EXIT
    trap 'STOP=1' TERM INT

    rm -rf "/tmp/drcom_round.$$" /tmp/drcom_http.*.$$ 2>/dev/null
    cleanup_policy
    reset_all_link_state
    PATH_MODE=""
    SYNC_QUIET=0
    NOW=$(date +%s)
    UPNOW=$(uptime_sec)
    STATE="none"
    STATE_SINCE=$NOW
    LAST_EVENT="守护进程已启动"
    traffic_load
    log "drcom v9 启动：有线 ${WAN_DEV}（账号 ${USER:-未配置}） + 5G 中继 ${WIFI_DEV}（${WIFI_ENABLED}，账号 ${WIFI_USER:-未配置}） + CPE ${CPE_DEV}；5G 中继按手机身份登录"
    sync_links

    # 启动时立即判断已有会话，不等稳定窗口；之后每轮三路并发、每路依次回退。
    probe_all_links
    [ "$STOP" -ne 0 ] && return 0
    if [ "$WAN_ONLINE" = "1" ]; then
        WAN_ACTIVE=1; WAN_FAIL=0; WAN_STREAK=0; WAN_SINCE=0; WAN_NEXT=0; WAN_BACKOFF=$LOGIN_FIRST
    fi
    if [ "$WIFI_ENABLED" = "1" ] && [ "$WIFI_ONLINE" = "1" ]; then
        WIFI_ACTIVE=1; WIFI_FAIL=0; WIFI_STREAK=0; WIFI_SINCE=0; WIFI_NEXT=0; WIFI_BACKOFF=$LOGIN_FIRST
    fi
    [ "$WAN_IP" = "" ] || [ "$WAN_ONLINE" = "1" ] || log "启动时 ${WAN_IP} 探测未通过，稍后尝试重新登录"
    [ "$WIFI_ENABLED" != "1" ] || [ "$WIFI_IP" = "" ] || [ "$WIFI_ONLINE" = "1" ] || log "启动时 ${WIFI_IP} 探测未通过，稍后尝试重新登录"
    NOW=$(date +%s)
    UPNOW=$(uptime_sec)
    log "启动探测：有线=${WAN_ONLINE} 5G 中继=${WIFI_ONLINE} CPE=${CPE_ONLINE}"
    apply_mode
    NOW=$(date +%s)
    UPNOW=$(uptime_sec)
    write_status

    while [ "$STOP" -eq 0 ]; do
        NOW=$(date +%s)
        UPNOW=$(uptime_sec)
        sync_links
        traffic_update

        probe_all_links || break
        [ "$STOP" -ne 0 ] && break

        update_link_state WAN
        if [ "$WIFI_ENABLED" = "1" ]; then
            update_link_state WIFI
        else
            WIFI_ACTIVE=0; WIFI_ONLINE=0; WIFI_FAIL=0; WIFI_STREAK=0; WIFI_SINCE=0; WIFI_NEXT=0
        fi

        # 状态一旦变化（如掉线移出或稳定恢复），立即切换出口路由，
        # 避免后续同步登录/联网验证超时阻塞主路径切换。
        NOW=$(date +%s)
        UPNOW=$(uptime_sec)
        apply_mode
        write_status
        [ "$STOP" -ne 0 ] && break

        if [ "$WAN_ACTIVE" != "1" ] && [ -n "$WAN_IP" ] && [ "$WAN_ONLINE" != "1" ] && [ "$UPNOW" -ge "$WAN_NEXT" ]; then
            attempt_login WAN
            [ "$STOP" -ne 0 ] && break
            NOW=$(date +%s)
            UPNOW=$(uptime_sec)
            write_status
        fi
        if [ "$WIFI_ENABLED" = "1" ] && [ "$WIFI_ACTIVE" != "1" ] && [ -n "$WIFI_IP" ] && [ "$WIFI_ONLINE" != "1" ] && [ "$UPNOW" -ge "$WIFI_NEXT" ]; then
            attempt_login WIFI
            [ "$STOP" -ne 0 ] && break
            NOW=$(date +%s)
            UPNOW=$(uptime_sec)
            write_status
        fi
        [ "$STOP" -ne 0 ] && break

        sleep "$LOOP_SLEEP" &
        wait $!
    done

    log "drcom 守护进程停止"
    STATE="stopped"
    PATH_MODE="stopped"
    STATE_SINCE=$(date +%s)
    WAN_ONLINE=0; WAN_ACTIVE=0; WAN_FAIL=0; WAN_STREAK=0; WAN_SINCE=0
    WIFI_ONLINE=0; WIFI_ACTIVE=0; WIFI_FAIL=0; WIFI_STREAK=0; WIFI_SINCE=0
    CPE_ONLINE=0
    LAST_EVENT="服务已停止"
    NOW=$STATE_SINCE
    write_status
    cleanup_policy
    exit 0
}

# ---------- 命令行 ----------
show_status() {
    if [ -f "$STATUS_FILE" ]; then
        cat "$STATUS_FILE"
        echo
    else
        echo "尚无状态文件 ${STATUS_FILE}（服务未运行过或已关闭）"
    fi
}

do_check() {
    load_config
    SYNC_QUIET=1
    NOW=$(date +%s)
    sync_links
    probe_all_links
    if [ -n "$WAN_IP" ] && [ "$WAN_ONLINE" = "1" ]; then
        echo "有线校园网（${WAN_DEV}）在线  ip=${WAN_IP} gw=${WAN_GW:-none}"
    else
        echo "有线校园网（${WAN_DEV}）离线  ip=${WAN_IP:-none} gw=${WAN_GW:-none}"
    fi
    if [ "$WIFI_ENABLED" != "1" ]; then
        echo "5G 中继校园网（${WIFI_DEV}）未启用  ip=${WIFI_IP:-none}"
    elif [ -n "$WIFI_IP" ] && [ "$WIFI_ONLINE" = "1" ]; then
        echo "5G 中继校园网（${WIFI_DEV}）在线  ip=${WIFI_IP} gw=${WIFI_GW:-none}"
    else
        echo "5G 中继校园网（${WIFI_DEV}）离线  ip=${WIFI_IP:-none} gw=${WIFI_GW:-none}"
    fi
    if [ -n "$CPE_IP" ] && [ "$CPE_ONLINE" = "1" ]; then
        echo "CPE（${CPE_DEV}）在线  ip=${CPE_IP} gw=${CPE_GW:-none}"
    else
        echo "CPE（${CPE_DEV}）离线  ip=${CPE_IP:-none} gw=${CPE_GW:-none}"
    fi
    echo "drcom ip rules（150 守卫 / 170 fwmark / 190 有线索 / 191 无线 / 192 CPE / 195 有线认证 / 196 无线认证）:"
    ip rule show 2>/dev/null | grep -E "^(${PREF_GUARD}|${PREF_FWMARK}|${PREF_WAN_PROBE}|${PREF_WIFI_PROBE}|${PREF_CPE_PROBE}|${PREF_WAN_PORTAL}|${PREF_WIFI_PORTAL}|193|194):" || echo "  (不存在)"
    echo "有线分流占比=${WAN_SHARE}%（5G 中继 $((100 - WAN_SHARE))%）"
    for t in "$WAN_TABLE" "$WIFI_TABLE" "$CPE_TABLE"; do
        echo "table ${t}:"
        ip route show table "$t" 2>/dev/null | sed 's/^/  /'
    done
    echo "nft table inet drcom_lb:"
    nft list table inet drcom_lb 2>/dev/null | sed 's/^/  /' || true
    echo "default routes:"
    ip route show default 2>/dev/null | sed 's/^/  /'
}

do_cleanup() {
    load_config
    cleanup_policy
    echo "已清理 drcom 策略规则、双线 nft 分流表、探测/认证路由表、metric10 覆盖路由、conntrack 与 flowtable"
}

usage() {
    cat <<'EOF'
用法:
  /etc/drcom.sh daemon   # 由 procd 启动，前台单实例守护
  /etc/drcom.sh status   # 打印 /tmp/drcom.status.json
  /etc/drcom.sh check    # 立即探测三条线路和策略路由
  /etc/drcom.sh cleanup  # 只清理本脚本添加的规则/路由/nft 表/连接跟踪
  /etc/init.d/drcom start|stop|restart|reload|enable|disable
EOF
}

case "$1" in
    daemon)
        run_daemon
        ;;
    status)
        show_status
        ;;
    check)
        do_check
        ;;
    cleanup)
        do_cleanup
        ;;
    help|-h|--help|'')
        usage
        ;;
    *)
        usage
        exit 1
        ;;
esac
