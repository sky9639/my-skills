#!/usr/bin/env bash
# 用法：./diagnose_mac.sh [--quick] [--speed] [--watch [秒]] [--lan] [主路由IPv4] [子路由IPv4] [NAS IPv4]

set -u

QUICK=0
FORCE_SPEED=0
WATCH_SECS=0
SCAN_LAN=0
PING_COUNT=10
PING_TIMEOUT=6

while [ "$#" -gt 0 ]; do
  case "$1" in
    --quick)
      QUICK=1
      PING_COUNT=4
      PING_TIMEOUT=3
      shift
      ;;
    --speed)
      FORCE_SPEED=1
      shift
      ;;
    --lan)
      SCAN_LAN=1
      shift
      ;;
    --watch)
      if [ "$#" -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -gt 0 ]; then
        WATCH_SECS="$2"
        shift 2
      else
        WATCH_SECS=30
        shift
      fi
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "未知参数: $1" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

MAIN_GW="${1:-}"
CHILD_IP="${2:-}"
NAS_IP="${3:-}"

TMP_WATCH_GW=""
TMP_WATCH_PUB=""
TMP_PING6=""
cleanup() {
  [ -n "$TMP_WATCH_GW" ] && rm -f "$TMP_WATCH_GW"
  [ -n "$TMP_WATCH_PUB" ] && rm -f "$TMP_WATCH_PUB"
  [ -n "$TMP_PING6" ] && rm -f "$TMP_PING6"
}
trap cleanup EXIT

route_field() {
  awk -v field="$1:" '$1 == field {print $2; exit}'
}

run_ping6_bounded() {
  local secs="$1"
  shift
  TMP_PING6="/tmp/wifidoctor_ping6.$$"
  : > "$TMP_PING6"
  "$@" > "$TMP_PING6" 2>&1 &
  local pid=$!
  local waited=0
  local max_ticks=$((secs * 5))
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$max_ticks" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      sleep 0.2
      kill -KILL "$pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
    waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null || true
  cat "$TMP_PING6" 2>/dev/null || true
  rm -f "$TMP_PING6"
  TMP_PING6=""
}

mask_ipv6() {
  local addr="$1"
  local prefix
  prefix=$(echo "$addr" | cut -d':' -f1-4)
  echo "${prefix}:xxxx:xxxx:xxxx:xxxx"
}

DEFAULT_INFO=$(route -n get -inet default 2>/dev/null || true)
ACTIVE_IF=$(route_field interface <<< "$DEFAULT_INFO")
if [ -z "$MAIN_GW" ]; then
  case "$ACTIVE_IF" in
    en*|bridge*) MAIN_GW=$(route_field gateway <<< "$DEFAULT_INFO") ;;
  esac
fi

echo "=== 1. 默认 IPv4 路由 ==="
echo "出口接口：${ACTIVE_IF:-未知}"
echo "局域网网关：${MAIN_GW:-未识别，可手动指定主路由 IPv4 地址}"

echo
echo "=== 2. 网卡状态和链路协商 ==="
LINK_CAP_100=0
CORP_WIFI=0
WIRED_UNUSED=0
WIRED_ACTIVE_IF=""
DFS_CH=0
WIFI_CH=""
CO_CH_COUNT=0
WIFI_RSSI=""
AWDL_UP=0
HW_PORTS=$(networksetup -listallhardwareports 2>/dev/null || true)
WIFI_IF=$(awk -F ': ' '/^Hardware Port: (Wi-Fi|AirPort)$/ {getline; print $2; exit}' <<< "$HW_PORTS")
if [ -n "$ACTIVE_IF" ]; then
  echo "--- $ACTIVE_IF ---"
  ACTIVE_INFO=$(ifconfig "$ACTIVE_IF" 2>/dev/null | awk '/inet |media:|status:/')
  printf '%s\n' "$ACTIVE_INFO"
  if grep -q "100baseTX" <<< "$ACTIVE_INFO"; then
    LINK_CAP_100=1
    echo "⚠️ 检测到百兆协商 (100baseTX)：速度会被限制在 ~94 Mbps，请优先排查 4 芯网线、百兆端口或水晶头。"
  fi
fi

# 检查是否插着有线网口但默认路由仍走在 Wi-Fi（Mac 扩展坞/服务顺序错乱常见）
if [ -n "$WIFI_IF" ] && [ "$ACTIVE_IF" = "$WIFI_IF" ]; then
  while IFS= read -r dev; do
    [ -z "$dev" ] && continue
    [ "$dev" = "$WIFI_IF" ] && continue
    if ifconfig "$dev" 2>/dev/null | grep -q "status: active" && ifconfig "$dev" 2>/dev/null | grep -q "inet "; then
      WIRED_UNUSED=1
      WIRED_ACTIVE_IF="$dev"
      echo "⚠️ 插线却走 Wi-Fi 误配：检测到有线接口 $dev 已连接并拿到 IP，但默认流量仍在 Wi-Fi ($WIFI_IF)！请在系统设置「网络 → 设定服务顺序」把有线拖到 Wi-Fi 上方。"
      break
    fi
  done <<< "$(awk '/Hardware Port:/ {port=$0; getline; if (port !~ /Wi-Fi|AirPort|Thunderbolt Bridge/ && $1 == "Device:") print $2}' <<< "$HW_PORTS")"
fi

if [ -n "$WIFI_IF" ]; then
  WIFI_STATUS=$(ifconfig "$WIFI_IF" 2>/dev/null | awk '/inet |media:|status:/')
  if [ "$WIFI_IF" != "$ACTIVE_IF" ]; then
    printf '%s\n' "--- $WIFI_IF ---" "$WIFI_STATUS"
  fi
  if grep -q "status: active" <<< "$WIFI_STATUS"; then
    AIRPORT_FULL=$(system_profiler SPAirPortDataType 2>/dev/null || true)
    WIFI_INFO=$(awk '/Current Network Information:/{flag=1; print; next} /Other Local Wi-Fi Networks:/{if(flag) exit} flag{print}' <<< "$AIRPORT_FULL")
    if [ -n "$WIFI_INFO" ]; then
      printf '%s\n' "$WIFI_INFO"
      WIFI_RSSI=$(awk -F': ' '/Signal \/ Noise:/ {split($2,a," "); gsub(/[^0-9-]/,"",a[1]); print a[1]; exit}' <<< "$WIFI_INFO")
      WIFI_CH=$(awk -F': ' '/Channel:/ {split($2,a," "); gsub(/[^0-9]/,"",a[1]); print a[1]; exit}' <<< "$WIFI_INFO")
      if grep -qiE "Enterprise|802\.1X" <<< "$WIFI_INFO"; then
        CORP_WIFI=1
        echo "🏢 检测到企业 Wi-Fi 环境（WPA2/WPA3 Enterprise / 802.1X）：免给家用光猫/路由器修改建议，重点排查端侧 DNS/代理/IPv6 与本机后台流量。"
      elif grep -qi "5GHz" <<< "$WIFI_INFO" && grep -qi "20MHz" <<< "$WIFI_INFO"; then
        echo "ℹ️ 检测到 5GHz 仅 20MHz 频宽（常见于高密办公/酒店环境或家用路由误锁 20MHz，单设备无线速率上限偏低）。"
      fi
      if [ -n "$WIFI_CH" ]; then
        CO_CH_COUNT=$(awk -v ch="$WIFI_CH" '
          /Other Local Wi-Fi Networks:/ {other=1}
          other && $0 ~ ("Channel: " ch " \\(") {c++}
          END {print c+0}
        ' <<< "$AIRPORT_FULL")
        echo "同频邻居 AP 数量（信道 ${WIFI_CH}）：${CO_CH_COUNT} 个"
        if [ "$WIFI_CH" -ge 52 ] 2>/dev/null && [ "$WIFI_CH" -le 144 ] 2>/dev/null; then
          DFS_CH=1
          if [ "$CORP_WIFI" = 1 ]; then
            echo "ℹ️ 当前处于 DFS 雷达信道（信道 ${WIFI_CH}，52–144）：企业无线由 IT 统一调度，偶发断流约 1 分钟可能是雷达退避。"
          else
            echo "⚠️ 当前处于 DFS 雷达信道（信道 ${WIFI_CH}，52–144）：偶发断流约 1 分钟可能是雷达退避，建议改固定非 DFS 信道（36–48 或 149–161）。"
          fi
        elif [ "$CO_CH_COUNT" -ge 4 ]; then
          echo "🟡 信道 ${WIFI_CH} 同频邻居较多（${CO_CH_COUNT} 个），晚高峰无线容易互相抢占。"
        fi
      fi
    fi
  fi
fi

if ifconfig awdl0 2>/dev/null | head -n 1 | grep -qE "<[^>]*UP"; then
  AWDL_UP=1
fi

echo
echo "=== 3. 分段 Ping（空闲基线与三路对照） ==="
LAST_LOSS="100"
LAST_AVG="0"
LAST_MAX="0"
LAST_STD="0"
run_ping() {
  local label="$1"
  local target="$2"
  local count="${3:-$PING_COUNT}"
  local probe_if output stats_line rtt_vals
  probe_if=$(route -n get -inet "$target" 2>/dev/null | route_field interface)
  echo "--- $label ($target)，出口接口 ${probe_if:-未知} ---"
  case "$probe_if" in
    utun*|tun*|ppp*|ipsec*) echo "探测经过隧道，请结合 VPN/代理路径解读。" ;;
  esac
  output=$(ping -n -i 0.2 -c "$count" -W 1000 -t "$PING_TIMEOUT" "$target" 2>&1)
  printf '%s\n' "$output" | tail -n 3
  stats_line=$(grep "packet loss" <<< "$output" | head -n 1 || true)
  LAST_LOSS=$(awk -F', ' '{for(i=1;i<=NF;i++) if($i ~ /packet loss/){gsub(/[^0-9.]/,"",$i); print $i; exit}}' <<< "$stats_line")
  [ -z "$LAST_LOSS" ] && LAST_LOSS="100"
  rtt_vals=$(awk -F'= ' '/round-trip|rtt/ {split($2,a,"/"); print a[2], a[3], a[4]}' <<< "$output" | head -n 1 || true)
  LAST_AVG=$(awk '{print $1}' <<< "$rtt_vals")
  LAST_MAX=$(awk '{print $2}' <<< "$rtt_vals")
  LAST_STD=$(awk '{print $3}' <<< "$rtt_vals")
  [ -z "$LAST_AVG" ] && LAST_AVG="0"
  [ -z "$LAST_MAX" ] && LAST_MAX="0"
  [ -z "$LAST_STD" ] && LAST_STD="0"
}

GW_LOSS=""
GW_AVG="0"
GW_MAX="0"
GW_STD="0"
CONTRAST_COUNT=$( [ "$QUICK" = 1 ] && echo 3 || echo 5 )
[ -n "$CHILD_IP" ] && run_ping "Mesh 子节点" "$CHILD_IP" "$PING_COUNT"
[ -n "$NAS_IP" ] && run_ping "局域网 NAS" "$NAS_IP" "$PING_COUNT"
if [ -n "$MAIN_GW" ]; then
  run_ping "主路由或默认网关" "$MAIN_GW" "$PING_COUNT"
  GW_LOSS="$LAST_LOSS"
  GW_AVG="$LAST_AVG"
  GW_MAX="$LAST_MAX"
  GW_STD="$LAST_STD"
fi
run_ping "公网探测 1：AliDNS (国内基线)" "223.5.5.5" "$PING_COUNT"
PUB_LOSS="$LAST_LOSS"
PUB_AVG="$LAST_AVG"
PUB_STD="$LAST_STD"

run_ping "公网探测 2：DNSPod (跨网对照)" "119.29.29.29" "$CONTRAST_COUNT"
PUB2_LOSS="$LAST_LOSS"
PUB2_AVG="$LAST_AVG"

run_ping "公网探测 3：Cloudflare (国际出口对照)" "1.1.1.1" "$CONTRAST_COUNT"
INTL_LOSS="$LAST_LOSS"
INTL_AVG="$LAST_AVG"

CROSS_NET_WARN=0
INTL_CONGEST_WARN=0
if awk "BEGIN{exit !($PUB_LOSS < 5 && $PUB_AVG < 50 && ($PUB2_LOSS >= 10 || $PUB2_AVG >= 100))}"; then
  CROSS_NET_WARN=1
  echo "🟡 跨网对照提示：223.5.5.5 正常 (${PUB_AVG}ms) 但跨网节点 119.29.29.29 偏高 (${PUB2_AVG}ms, 丢包 ${PUB2_LOSS}%)，属国内跨网路由差异。"
fi
if awk "BEGIN{exit !($PUB_LOSS < 5 && $PUB_AVG < 50 && ($INTL_LOSS >= 10 || $INTL_AVG >= 180))}"; then
  INTL_CONGEST_WARN=1
  echo "ℹ️ 国际对照提示：国内基线正常 (${PUB_AVG}ms) 但国际节点 1.1.1.1 延迟/丢包升高 (${INTL_AVG}ms, 丢包 ${INTL_LOSS}%)，属国际出口或代理节点波动，非家里 Wi-Fi 问题。"
fi

WATCH_SUMMARY=""
WATCH_SPIKE=0
if [ "$WATCH_SECS" -gt 0 ]; then
  echo
  echo "--- 长时尾延迟监控（--watch ${WATCH_SECS}s，0.5s 间隔采样 P95/P99） ---"
  WATCH_COUNT=$((WATCH_SECS * 2))
  WATCH_TO=$((WATCH_SECS + 3))
  TMP_WATCH_PUB="/tmp/wifidoctor_watch_pub.$$"
  ping -n -i 0.5 -c "$WATCH_COUNT" -W 1000 -t "$WATCH_TO" "223.5.5.5" > "$TMP_WATCH_PUB" 2>&1 &
  PID_PUB=$!
  PID_GW=""
  if [ -n "$MAIN_GW" ]; then
    TMP_WATCH_GW="/tmp/wifidoctor_watch_gw.$$"
    ping -n -i 0.5 -c "$WATCH_COUNT" -W 1000 -t "$WATCH_TO" "$MAIN_GW" > "$TMP_WATCH_GW" 2>&1 &
    PID_GW=$!
  fi
  wait "$PID_PUB" || true
  [ -n "$PID_GW" ] && { wait "$PID_GW" || true; }

  analyze_watch() {
    local label="$1"
    local file="$2"
    local rtts total_rx loss spikes stats
    rtts=$(awk -F'time=' '/time=/{split($2,a," "); print a[1]}' "$file" | sort -n)
    total_rx=$(grep -c . <<< "$rtts" || true)
    loss=$(awk -F', ' '/packet loss/{for(i=1;i<=NF;i++) if($i ~ /packet loss/){gsub(/[^0-9.]/,"",$i); print $i; exit}}' "$file")
    [ -z "$loss" ] && loss="100"
    if [ "${total_rx:-0}" -eq 0 ]; then
      echo "  $label: 全部超时 (丢包 ${loss}%)"
      return
    fi
    spikes=$(awk '$1 >= 100 {c++} END{print c+0}' <<< "$rtts")
    stats=$(awk '
      {a[NR]=$1; s+=$1}
      END {
        n=NR;
        p95=int((n*95+99)/100); if(p95<1)p95=1; if(p95>n)p95=n;
        p99=int((n*99+99)/100); if(p99<1)p99=1; if(p99>n)p99=n;
        printf "min=%.1f avg=%.1f P95=%.1f P99=%.1f max=%.1f", a[1], s/n, a[p95], a[p99], a[n];
      }
    ' <<< "$rtts")
    echo "  $label (${total_rx}/${WATCH_COUNT}, 丢包 ${loss}%): ${stats} ms｜尖刺(>=100ms): ${spikes}次"
    if [ "$spikes" -gt 0 ] || awk "BEGIN{exit !($loss >= 3)}"; then
      WATCH_SPIKE=1
    fi
    WATCH_SUMMARY="${WATCH_SUMMARY}${label} ${stats}ms(尖刺${spikes}次); "
  }

  [ -n "$TMP_WATCH_GW" ] && [ -f "$TMP_WATCH_GW" ] && analyze_watch "网关($MAIN_GW)" "$TMP_WATCH_GW"
  [ -f "$TMP_WATCH_PUB" ] && analyze_watch "公网(223.5.5.5)" "$TMP_WATCH_PUB"
fi

echo
echo "=== 4. DNS 解析耗时与配置 ==="
DNS_FLAG="OK"
DNS_SUMMARY="未获取"
SYS_DNS_MS=""
ALI_DNS_MS=""
SCUTIL_DNS_SUM=$(scutil --dns 2>/dev/null | awk '/^resolver #1/{f=1} f{print; if(/^[[:space:]]*$/) exit}' | grep -E "resolver #1|nameserver\[|flags|reach" || true)
if [ -n "$SCUTIL_DNS_SUM" ]; then
  while IFS= read -r line; do
    if [[ "$line" =~ nameserver\[[0-9]+\][[:space:]]*:[[:space:]]*([0-9a-fA-F:]+) ]] && [[ "${BASH_REMATCH[1]}" == *:* ]]; then
      ip6="${BASH_REMATCH[1]}"
      if [[ ! "$ip6" =~ ^(fe80:|fd|fc|::1) ]]; then
        masked=$(mask_ipv6 "$ip6")
        line="${line/$ip6/$masked}"
      fi
    fi
    printf '%s\n' "$line"
  done <<< "$SCUTIL_DNS_SUM"
fi

if command -v dig >/dev/null 2>&1; then
  SYS_DIG=$(dig +tries=1 +time=2 +stats www.baidu.com 2>/dev/null || true)
  SYS_DNS_MS=$(awk '/Query time:/ {print $4; exit}' <<< "$SYS_DIG")
  SYS_DNS_SRV=$(awk '/SERVER:/ {print $3; exit}' <<< "$SYS_DIG")
  ALI_DIG=$(dig @223.5.5.5 +tries=1 +time=2 +stats www.baidu.com 2>/dev/null || true)
  ALI_DNS_MS=$(awk '/Query time:/ {print $4; exit}' <<< "$ALI_DIG")
  echo "系统默认 DNS 解析耗时：${SYS_DNS_MS:-超时/失败} ms (${SYS_DNS_SRV:-未知})｜223.5.5.5 直连：${ALI_DNS_MS:-超时/失败} ms"
  if [ -z "$SYS_DNS_MS" ] && [ -n "$ALI_DNS_MS" ]; then
    DNS_FLAG="RED"
    DNS_SUMMARY="系统默认 DNS 超时，但直连 223.5.5.5 正常 (${ALI_DNS_MS} ms)"
    echo "🔴 警告：$DNS_SUMMARY"
  elif [ -n "$SYS_DNS_MS" ] && [ -n "$ALI_DNS_MS" ]; then
    DNS_DIFF=$((SYS_DNS_MS - ALI_DNS_MS))
    if [ "$DNS_DIFF" -gt 200 ] || [ "$SYS_DNS_MS" -ge 300 ]; then
      DNS_FLAG="RED"
      DNS_SUMMARY="系统 DNS 解析慢 (${SYS_DNS_MS} ms vs 223.5.5.5 ${ALI_DNS_MS} ms，差值 +${DNS_DIFF} ms)"
      echo "🔴 警告：$DNS_SUMMARY — 典型“测速很快但打开网页/App 先转圈”原因。"
    elif [ "$DNS_DIFF" -gt 100 ]; then
      DNS_FLAG="WARN"
      DNS_SUMMARY="系统 DNS 略慢 (${SYS_DNS_MS} ms vs 223.5.5.5 ${ALI_DNS_MS} ms，差值 +${DNS_DIFF} ms)"
      echo "🟡 提示：$DNS_SUMMARY"
    else
      DNS_SUMMARY="正常 (系统 ${SYS_DNS_MS} ms / 223.5.5.5 ${ALI_DNS_MS} ms)"
    fi
  elif [ -n "$SYS_DNS_MS" ]; then
    if [ "$SYS_DNS_MS" -ge 300 ]; then
      DNS_FLAG="RED"
      DNS_SUMMARY="系统 DNS 偏慢 ${SYS_DNS_MS} ms（223.5.5.5 直连受限）"
    elif [ "$SYS_DNS_MS" -ge 150 ]; then
      DNS_FLAG="WARN"
      DNS_SUMMARY="系统 DNS 略慢 ${SYS_DNS_MS} ms（223.5.5.5 直连受限）"
    else
      DNS_SUMMARY="系统 DNS ${SYS_DNS_MS} ms（223.5.5.5 直连受限）"
    fi
  else
    DNS_FLAG="WARN"
    DNS_SUMMARY="DNS 查询超时或当前受限"
  fi
else
  echo "未检测到 dig 命令，跳过 DNS 耗时对比。"
fi

echo
echo "=== 5. 系统代理、隐形网络扩展与绕过配置 ==="
scutil --proxy 2>/dev/null | grep -E "HTTPEnable|HTTPPort|HTTPSEnable|HTTPSPort|SOCKSEnable|SOCKSPort|ProxyAutoConfigEnable|ExceptionsList|^[[:space:]]+[0-9]+ :" || true
PUBLIC_PROBE_IF=$(route -n get -inet 223.5.5.5 2>/dev/null | route_field interface || true)
PROXY_WARN=0
NETEXT_ACTIVE=0
if scutil --proxy 2>/dev/null | grep -Eq "(HTTPEnable|HTTPSEnable|SOCKSEnable|ProxyAutoConfigEnable) : 1"; then
  PROXY_WARN=1
fi
case "$PUBLIC_PROBE_IF" in
  utun*|tun*|ppp*|ipsec*) PROXY_WARN=1 ;;
esac

NETEXT_LINES=$(systemextensionsctl list 2>/dev/null | grep -i "activated enabled" || true)
NC_LINES=$(scutil --nc list 2>/dev/null | grep -i "(Connected)" || true)
if [ -n "$NETEXT_LINES" ]; then
  NETEXT_ACTIVE=1
  echo "--- 已激活网络扩展 (透明代理/安全滤网可能绕过系统代理设置生效) ---"
  printf '%s\n' "$NETEXT_LINES"
fi
if [ -n "$NC_LINES" ]; then
  NETEXT_ACTIVE=1
  echo "--- 已连接 VPN/Network Service ---"
  printf '%s\n' "$NC_LINES"
fi

echo
echo "=== 6. 本机后台流量与网卡错误帧快照（1 秒采样） ==="
STAT_IF="${ACTIVE_IF:-$WIFI_IF}"
BG_TX_HIGH=0
NIC_ERR_WARN=0
BG_RX_MBPS="0.00"
BG_TX_MBPS="0.00"
DIERRS=0
DOERRS=0
IERRS_TOTAL=0
OERRS_TOTAL=0
if [ -n "$STAT_IF" ]; then
  read_if_stats() {
    netstat -ibn 2>/dev/null | awk -v iface="$1" '$1 == iface && $3 ~ /<Link/ {print $(NF-5), $(NF-4), $(NF-2), $(NF-1); exit}'
  }
  S1=$(read_if_stats "$STAT_IF")
  sleep 1
  S2=$(read_if_stats "$STAT_IF")
  if [ -n "$S1" ] && [ -n "$S2" ]; then
    IERR1=$(awk '{print $1}' <<< "$S1")
    RX1=$(awk '{print $2}' <<< "$S1")
    OERR1=$(awk '{print $3}' <<< "$S1")
    TX1=$(awk '{print $4}' <<< "$S1")
    IERR2=$(awk '{print $1}' <<< "$S2")
    RX2=$(awk '{print $2}' <<< "$S2")
    OERR2=$(awk '{print $3}' <<< "$S2")
    TX2=$(awk '{print $4}' <<< "$S2")
    IERRS_TOTAL="${IERR2:-0}"
    OERRS_TOTAL="${OERR2:-0}"
    DIERRS=$((IERR2 - IERR1))
    DOERRS=$((OERR2 - OERR1))
    [ "$DIERRS" -lt 0 ] && DIERRS=0
    [ "$DOERRS" -lt 0 ] && DOERRS=0
    BG_RX_MBPS=$(awk -v a="$RX1" -v b="$RX2" 'BEGIN{d=b-a; if(d<0)d=0; printf "%.2f", d*8/1000000}')
    BG_TX_MBPS=$(awk -v a="$TX1" -v b="$TX2" 'BEGIN{d=b-a; if(d<0)d=0; printf "%.2f", d*8/1000000}')
    echo "接口 $STAT_IF 空闲后台速率：下行 ${BG_RX_MBPS} Mbps｜上行 ${BG_TX_MBPS} Mbps"
    echo "接口 $STAT_IF 物理错误帧 (Ierrs/Oerrs)：累计 ${IERRS_TOTAL} / ${OERRS_TOTAL}｜1秒新增 +${DIERRS} / +${DOERRS}"
    if awk "BEGIN{exit !($BG_TX_MBPS >= 1.5)}"; then
      BG_TX_HIGH=1
      echo "⚠️ 本机当前正在持续后台上传（${BG_TX_MBPS} Mbps），可能为 iCloud / 网盘 / 同步 / 系统更新偷跑，极易引发家用上行 Bufferbloat 飙升。"
      if command -v nettop >/dev/null 2>&1; then
        echo "  近期累计上传 Top 3 进程 (nettop 只读快照)："
        nettop -P -L 1 -n -J bytes_out 2>/dev/null | awk -F',' 'NR>1 && $2+0 > 0 {printf "%.1f MB  %s\n", $2/1048576, $1}' | sort -rn | head -n 3 | sed 's/^/    /' || true
      fi
    fi
    if [ "$DIERRS" -gt 0 ] || [ "$DOERRS" -gt 0 ] || { [ "$STAT_IF" != "$WIFI_IF" ] && [ "$((IERRS_TOTAL + OERRS_TOTAL))" -ge 50 ]; }; then
      NIC_ERR_WARN=1
      echo "⚠️ 检测到网卡错误帧（抓“伪千兆”）：即使协商显示千兆，水晶头氧化、劣质网线或 USB 扩展坞掉帧也会拖垮单线程吞吐。"
    fi
  else
    echo "未采集到接口 $STAT_IF 字节计数。"
  fi
fi

echo
echo "=== 7. 公网 IPv6 真通探测（后缀已脱敏） ==="
CHECK_IF="${ACTIVE_IF:-$WIFI_IF}"
IPV6_STATUS="NONE"
IPV6_BLACKHOLE=0
if [ -n "$CHECK_IF" ]; then
  IPV6_LIST=$(ifconfig "$CHECK_IF" 2>/dev/null | awk '/inet6 / && $2 !~ /^fe80:/ && $2 !~ /^fd/ && $2 !~ /^fc/ {print $2}')
  if [ -n "$IPV6_LIST" ]; then
    while IFS= read -r addr; do
      [ -z "$addr" ] && continue
      echo "已检测到公网 IPv6：$(mask_ipv6 "$addr")"
    done <<< "$IPV6_LIST"
    if command -v ping6 >/dev/null 2>&1; then
      V6_OUT=$(run_ping6_bounded 3 ping6 -n -c 3 -i 0.3 2400:3200::1 || true)
      V6_RX=$(awk -F', ' '/packets received/ {for(i=1;i<=NF;i++) if($i ~ /received/){gsub(/[^0-9]/,"",$i); print $i; exit}}' <<< "$V6_OUT")
      [ -z "$V6_RX" ] && V6_RX=0
      if [ "$V6_RX" -gt 0 ]; then
        IPV6_STATUS="OK"
        echo "🟢 IPv6 外网连通正常 (2400:3200::1 收到 ${V6_RX}/3 包)。"
      else
        IPV6_STATUS="BLACKHOLE"
        IPV6_BLACKHOLE=1
        echo "🔴 ⚠️ IPv6 黑洞：本机拿到了公网 IPv6 地址，但 2400:3200::1 不通（浏览器会先等 IPv6 超时再回退 IPv4，造成明显卡顿）。"
      fi
    fi
  else
    echo "接口 ${CHECK_IF} 未检测到公网 IPv6 地址。"
  fi
fi

echo
echo "=== 8. MTU 黑洞探测 & 前 4 跳 Traceroute ==="
MTU_BLACKHOLE=0
MTU_STATUS="OK"
MTU_OUT=$(ping -D -s 1464 -c 2 -W 1000 -t 3 223.5.5.5 2>&1 || true)
if grep -qE "0\.0% packet loss|50\.0% packet loss" <<< "$MTU_OUT" && ! grep -q "Message too long" <<< "$MTU_OUT"; then
  echo "🟢 MTU 探测正常 (DF 1464B + 28B = 1492B 直达 223.5.5.5)。"
elif [ "$PUB_LOSS" != "100" ]; then
  MTU_1400=$(ping -D -s 1400 -c 2 -W 1000 -t 3 223.5.5.5 2>&1 || true)
  if grep -qE "0\.0% packet loss|50\.0% packet loss" <<< "$MTU_1400"; then
    MTU_BLACKHOLE=1
    MTU_STATUS="BLACKHOLE"
    echo "🔴 检测到 MTU 黑洞：56B 小包可通但 1464B 不通（1400B 可通），常见于 PPPoE 1492/1480 或 VPN MSS 未钳制，表现为测速正常但网页/图床加载卡死。"
  else
    MTU_STATUS="WARN"
    echo "🟡 大包 ICMP (DF 1464B / 1400B) 未收到回包，可能受网络策略或当前隧道限制。"
  fi
else
  MTU_STATUS="SKIP"
  echo "公网小包不可达，跳过 MTU 对比。"
fi

NAT_STATE="UNKNOWN"
CGNAT_SEEN=0
if command -v traceroute >/dev/null 2>&1; then
  TR_OUT=$(traceroute -n -m 4 -q 1 -w 1 223.5.5.5 2>&1 || true)
  RFC1918_HOPS=0
  NON_PRIV_HOPS=0
  SEEN_IPS=""
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([0-9]+)[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)(.*)$ ]]; then
      hop="${BASH_REMATCH[1]}"
      ip="${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"
      if awk -v ip="$ip" 'BEGIN{split(ip,o,"."); if(o[1]==10 || (o[1]==192 && o[2]==168) || (o[1]==172 && o[2]>=16 && o[2]<=31)) exit 0; exit 1}'; then
        if ! grep -qF "[$ip]" <<< "$SEEN_IPS"; then
          SEEN_IPS="${SEEN_IPS}[$ip]"
          RFC1918_HOPS=$((RFC1918_HOPS + 1))
        fi
        echo "  跳 $hop: $ip (内网)$rest"
      elif awk -v ip="$ip" 'BEGIN{split(ip,o,"."); if(o[1]==100 && o[2]>=64 && o[2]<=127) exit 0; exit 1}'; then
        CGNAT_SEEN=1
        NON_PRIV_HOPS=$((NON_PRIV_HOPS + 1))
        echo "  跳 $hop: $ip (运营商 CGNAT)$rest"
      else
        NON_PRIV_HOPS=$((NON_PRIV_HOPS + 1))
        masked_ip=$(awk -F'.' '{print $1"."$2"."$3".xxx"}' <<< "$ip")
        echo "  跳 $hop: $masked_ip (公网)$rest"
      fi
    elif [[ "$line" =~ ^[[:space:]]*([0-9]+)[[:space:]]+\* ]]; then
      echo "  $line"
    fi
  done <<< "$TR_OUT"

  if [ "$RFC1918_HOPS" -ge 2 ]; then
    NAT_STATE="DOUBLE_NAT"
    echo "⚠️ 前 4 跳出现 ${RFC1918_HOPS} 个不同私网地址：疑似双层 NAT（光猫大概率仍为路由模式、未改桥接，请勿直接改主路由 PPPoE）。"
  elif [ "$RFC1918_HOPS" -eq 1 ] && [ "$NON_PRIV_HOPS" -ge 1 ]; then
    NAT_STATE="SINGLE_NAT"
    echo "🟢 NAT 层级清晰（1 层私网直出）：主路由直接拨号或光猫已桥接。"
  elif [ "$RFC1918_HOPS" -eq 0 ] && [ "$NON_PRIV_HOPS" -eq 0 ]; then
    NAT_STATE="HIDDEN"
    echo "ℹ️ 前 4 跳 ICMP 超时未回显（常见于开启了代理 TUN 或路由器禁响应 TTL 超时）。"
  fi
  [ "$CGNAT_SEEN" = 1 ] && echo "ℹ️ 检测到运营商 CGNAT (100.64.x.x)，若联机/NAS 外网直连受限属运营商大内网属性。"
fi

echo
echo "=== 9. 吞吐与负载响应 (Bufferbloat) ==="
if [ "$QUICK" = 1 ] && [ "$FORCE_SPEED" = 0 ]; then
  echo "已跳过（--quick 模式）；加 --speed 可直接测吞吐，或在浏览器打开 https://speedtest.dayai.vip 测国内上下行与单线程比值。"
elif command -v networkQuality >/dev/null 2>&1; then
  if [ "$PROXY_WARN" = 1 ] || [ "$NETEXT_ACTIVE" = 1 ]; then
    echo "⚠️ 检测到系统代理或网络扩展已开启，以下 networkQuality 结果可能受代理节点影响（国内直连可在浏览器打开 https://speedtest.dayai.vip 对照）。"
  fi
  networkQuality -s 2>/dev/null || echo "networkQuality 执行失败或当前离线。"
else
  echo "当前系统不支持 networkQuality（需 macOS 12+）。"
fi

echo
if [ "$SCAN_LAN" = 1 ]; then
  echo "=== 9B. 局域网在线设备快扫 (--lan，MAC 后缀已脱敏) ==="
  arp -an 2>/dev/null | awk '
    function pad2(s) { s = toupper(s); return (length(s) == 1 ? "0" s : s); }
    {
      ip = $2; gsub(/[()]/, "", ip);
      mac = $4;
      if (mac == "(incomplete)" || mac == "" || ip ~ /\.255$/ || ip ~ /^(224|239|255)\./ || tolower(mac) == "ff:ff:ff:ff:ff:ff") next;
      n = split(mac, m, ":");
      if (n != 6) next;
      b1 = pad2(m[1]); b2 = pad2(m[2]); b3 = pad2(m[3]);
      oui = b1 ":" b2 ":" b3;
      second = substr(b1, 2, 1);
      vendor = "其他设备";
      if (second ~ /[26AE]/) {
        vendor = "移动/隐私设备(随机MAC)";
      } else if (oui ~ /^(64:64:4A|00:9E:C8|28:6C:07|34:CE:00|78:11:DC|50:64:2B|8C:BE:BE|C4:0B:CB|9C:9D:7E|F0:B4:29)$/) {
        vendor = "小米/Redmi";
      } else if (oui ~ /^(00:E0:FC|48:46:FB|88:CE:FA|D4:6A:A8|E0:24:7F|10:44:00|28:3C:E4|A4:CA:A0|70:8C:B6)$/) {
        vendor = "华为/荣耀";
      } else if (oui ~ /^(C8:80:6D|C8:5C:CC|F0:18:98|A4:83:E7|3C:06:30|14:7D:DA|AC:BC:32|BC:92:6B|88:66:5A|D0:81:7A)$/) {
        vendor = "Apple";
      } else if (oui ~ /^(C4:12:34|50:C7:BF|EC:17:2F|D8:07:B6|1C:3B:F3|B0:95:8E|84:16:F9)$/) {
        vendor = "TP-Link";
      } else if (oui ~ /^(04:92:26|2C:FD:A1|AC:9E:17|38:D5:47|F0:2F:74)$/) {
        vendor = "华硕 ASUS";
      } else if (oui ~ /^(00:11:32|90:09:D0)$/) {
        vendor = "群晖 Synology NAS";
      } else if (oui ~ /^(18:FE:34|24:0A:C4|30:AE:A4|7C:DF:A1)$/) {
        vendor = "乐鑫 IoT/智能家居";
      } else if (oui ~ /^(00:E0:4C|10:7B:44|80:FA:5B|98:FA:9B)$/) {
        vendor = "Realtek/PC 网卡";
      }
      total++;
      cnt[vendor]++;
      printf "  %-15s  %s:xx:xx:xx  [%s]\n", ip, oui, vendor;
    }
    END {
      printf "共发现 %d 台近期活跃局域网设备", total+0;
      first = 1;
      for (v in cnt) {
        printf "%s%s %d台", (first ? "（" : "，"), v, cnt[v];
        first = 0;
      }
      if (!first) printf "）";
      printf "\n";
    }
  '
  echo
fi
echo "=== 10. 自动体检结论与下一步建议 ==="
IS_WIFI_IF=0
if [ -n "$WIFI_IF" ] && [ "$ACTIVE_IF" = "$WIFI_IF" ]; then
  IS_WIFI_IF=1
fi

if [ "$LINK_CAP_100" = 1 ]; then
  PHY_LIGHT="🔴 红灯：检测到百兆协商 (100baseTX)，物理上限被锁死在 ~94 Mbps"
elif [ "$WIRED_UNUSED" = 1 ]; then
  PHY_LIGHT="🟡 黄灯：插着有线 ($WIRED_ACTIVE_IF) 但默认路由仍在 Wi-Fi ($ACTIVE_IF)"
elif [ "$NIC_ERR_WARN" = 1 ]; then
  PHY_LIGHT="🔴 红灯：网卡出现错误帧 (${IERRS_TOTAL}/${OERRS_TOTAL}, 新增 +${DIERRS}/+${DOERRS})，疑似伪千兆掉包"
elif [ "$CORP_WIFI" = 1 ]; then
  PHY_LIGHT="🏢 企业/高密 Wi-Fi ($ACTIVE_IF)：受控无线环境（免改家用光猫/路由建议）"
elif [ "$IS_WIFI_IF" = 1 ]; then
  PHY_LIGHT="🟢/🟡 无线接入 ($ACTIVE_IF)：信道 ${WIFI_CH:-未知}（同频邻居 ${CO_CH_COUNT} 个$( [ "$DFS_CH" = 1 ] && echo '，DFS 雷达信道' || echo '' )）"
else
  PHY_LIGHT="🟢 绿灯：物理链路握手正常 (${ACTIVE_IF}，错误帧 ${IERRS_TOTAL}/${OERRS_TOTAL})"
fi

GW_FLAG="OK"
if [ -z "$MAIN_GW" ]; then
  GW_LIGHT="🟡 黄灯：未识别直连网关（可能被 VPN/TUN 接管默认路由）"
  GW_FLAG="WARN"
elif awk "BEGIN{exit !($GW_LOSS >= 5 || $GW_AVG >= 20 || $GW_STD >= 10)}"; then
  GW_LIGHT="🔴 红灯：网关延迟/抖动偏高 (均值 ${GW_AVG}ms, 最大 ${GW_MAX}ms, 抖动 ${GW_STD}ms, 丢包 ${GW_LOSS}%)"
  GW_FLAG="RED"
elif awk "BEGIN{exit !($GW_LOSS > 0 || $GW_AVG > 6 || $GW_STD > 3 || $GW_MAX >= 25)}"; then
  GW_LIGHT="🟡 黄灯：网关有波动或尖刺 (均值 ${GW_AVG}ms, 最大 ${GW_MAX}ms, 抖动 ${GW_STD}ms, 丢包 ${GW_LOSS}%)"
  GW_FLAG="WARN"
else
  GW_LIGHT="🟢 绿灯：到主路由稳定 (均值 ${GW_AVG}ms, 抖动 ${GW_STD}ms, 丢包 ${GW_LOSS}%)"
fi

PUB_FLAG="OK"
if awk "BEGIN{exit !($PUB_LOSS >= 5 || $PUB_AVG >= 90)}"; then
  PUB_LIGHT="🔴 红灯：公网探测高延迟或丢包 (均值 ${PUB_AVG}ms, 丢包 ${PUB_LOSS}%)"
  PUB_FLAG="RED"
elif [ "$PROXY_WARN" = 1 ] || [ "$NETEXT_ACTIVE" = 1 ]; then
  PUB_LIGHT="🟡 黄灯：代理/网络扩展已开启（国内 ${PUB_AVG}ms / 跨网 ${PUB2_AVG}ms / 国际 ${INTL_AVG}ms）"
  PUB_FLAG="WARN"
else
  PUB_LIGHT="🟢 绿灯：三路连通稳定（223.5.5.5 ${PUB_AVG}ms｜跨网 ${PUB2_AVG}ms｜国际 ${INTL_AVG}ms）"
fi

AWDL_SPIKE=0
if [ "$IS_WIFI_IF" = 1 ] && awk "BEGIN{exit !($GW_MAX >= 25 || $GW_STD >= 5)}"; then
  if [ -n "$WIFI_RSSI" ] && [ "$WIFI_RSSI" -ge -65 ] 2>/dev/null; then
    AWDL_SPIKE=1
  elif [ "$AWDL_UP" = 1 ]; then
    AWDL_SPIKE=1
  fi
fi

echo "- 物理层（网线/网卡）：${PHY_LIGHT}"
echo "- 局域网网关（路由器/Mesh）：${GW_LIGHT}"
echo "- 公网出口与对照：${PUB_LIGHT}"
echo "- DNS 解析（对比 223.5.5.5）：$( [ "$DNS_FLAG" = "RED" ] && echo "🔴 ${DNS_SUMMARY}" || { [ "$DNS_FLAG" = "WARN" ] && echo "🟡 ${DNS_SUMMARY}" || echo "🟢 ${DNS_SUMMARY}"; } )"
echo "- 本机后台流量：${STAT_IF} 下行 ${BG_RX_MBPS} / 上行 ${BG_TX_MBPS} Mbps$( [ "$BG_TX_HIGH" = 1 ] && echo " (⚠️ 本机持续后台上传)" || echo "" )"
echo "- IPv6 / MTU / NAT：IPv6=${IPV6_STATUS}｜MTU=${MTU_STATUS}｜NAT=${NAT_STATE}$( [ "$NETEXT_ACTIVE" = 1 ] && echo "｜网络扩展=已激活" || echo "" )"
[ -n "$WATCH_SUMMARY" ] && echo "- 长时尾延迟：${WATCH_SUMMARY}"

echo
echo "【白话诊断】"
if [ "$LINK_CAP_100" = 1 ]; then
  echo "  真凶大概率在「网线或网口」：网卡仅握手到 100M，千兆宽带也被卡死在 94 Mbps。"
elif [ "$WIRED_UNUSED" = 1 ]; then
  echo "  明明插了网线（${WIRED_ACTIVE_IF}）却依然在用 Wi-Fi（${ACTIVE_IF}）上网，这是 macOS 网络服务顺序误配，白白承受无线延迟。"
elif [ "$NIC_ERR_WARN" = 1 ]; then
  echo "  抓到典型「伪千兆」：物理层虽显示协商正常，但正在产生接口错误帧（Ierrs/Oerrs），网线接触不良或扩展坞掉帧会让单线程网速暴跌。"
elif [ "$IPV6_BLACKHOLE" = 1 ]; then
  echo "  发现典型「IPv6 黑洞」：系统拿到了公网 IPv6 但外网不可达，网页/App 会先等 IPv6 超时再切 IPv4 导致频繁转圈。"
elif [ "$DNS_FLAG" = "RED" ]; then
  echo "  瓶颈在「DNS 解析卡顿」：测速带宽可能正常，但每次开网页或 App 都要先等 DNS 慢解析（${DNS_SUMMARY}）。"
elif [ "$MTU_BLACKHOLE" = 1 ]; then
  echo "  发现「MTU 黑洞」：小包 Ping 正常但大包无法直达，典型表现是测速正常但网页/图片/大接口经常卡住。"
elif [ "$BG_TX_HIGH" = 1 ]; then
  echo "  本机此刻正在持续后台上传（${BG_TX_MBPS} Mbps），大概率是网盘/iCloud/同步占满家用上行造成全局卡顿。"
elif [ "$CORP_WIFI" = 1 ]; then
  echo "  当前处于企业或高密 Wi-Fi 环境（免改家用光猫/路由器）：其余基础指标正常，若卡顿重点排查代理分流或内网隔离。"
elif [ "$GW_FLAG" = "RED" ]; then
  echo "  真凶在「家里无线/Mesh 内网段」：连本机到主路由的延迟抖动都已失真，和运营商无关。"
elif [ "$DFS_CH" = 1 ]; then
  echo "  当前连在 DFS 雷达信道（${WIFI_CH}）：如果家里偶发全员 Wi-Fi 断流一分钟左右，多半是路由器躲雷达切信道。"
elif [ "$AWDL_SPIKE" = 1 ]; then
  echo "  Wi-Fi 信号不弱但到网关出现周期性高延迟尖刺（最大 ${GW_MAX}ms），苹果 macOS 常见于 awdl0（隔空投送/随航/通用控制）扫频抢占。"
elif [ "$PUB_FLAG" = "RED" ]; then
  echo "  局域网内段尚可，瓶颈在「公网出口、代理节点或家里上行被上传打满」。"
elif [ "$WATCH_SPIKE" = 1 ]; then
  echo "  长时采样抓到间歇性 >100ms 延迟尖刺，即使 4 包快检正常也会在打游戏/开会时突然卡顿。"
elif [ "$PROXY_WARN" = 1 ] || [ "$NETEXT_ACTIVE" = 1 ]; then
  echo "  物理层和局域网基线正常；注意本机开启了代理/网络扩展，若只有特定国内软件或 NAS 卡顿，优先检查代理分流绕过规则。"
else
  echo "  本机物理层、网关、DNS 与三路出口指标均健康。若偶发卡顿未抓到，可加 --watch 30 连续抓 P95/P99 尾延迟。"
fi

echo
echo "【建议下一步】"
if [ "$LINK_CAP_100" = 1 ]; then
  echo "  1. 先做这一项：检查网线是否为 8 芯六类线、是否插在光猫/路由器的千兆口（非百兆口），换线后重跑本脚本验收。"
elif [ "$WIRED_UNUSED" = 1 ]; then
  echo "  1. 先做这一项：打开系统设置「网络 → 底部 … 按钮 → 设定服务顺序」，把有线网口拖到 Wi-Fi 最上方。"
elif [ "$NIC_ERR_WARN" = 1 ]; then
  echo "  1. 先做这一项：重插或更换网线/Type-C 有线扩展坞，再跑一次本脚本看 Ierrs/Oerrs 新增是否归 0。"
elif [ "$IPV6_BLACKHOLE" = 1 ]; then
  echo "  1. 先做这一项：临时将当前网卡的「配置 IPv6」改为「仅限本地链路」（或关闭无效 IPv6）后复测网页打开速度。"
elif [ "$DNS_FLAG" = "RED" ]; then
  echo "  1. 先做这一项：将当前网络 DNS 临时改为 223.5.5.5（并关闭异常 DoH/DoT），测试网页秒开是否恢复。"
elif [ "$MTU_BLACKHOLE" = 1 ]; then
  echo "  1. 先做这一项：检查 VPN 客户端或路由器 PPPoE MTU/MSS 钳制（建议设为 1480/1492 对应 MSS 1440）。"
elif [ "$BG_TX_HIGH" = 1 ]; then
  echo "  1. 先做这一项：打开「活动监视器 → 网络」确认并暂停正在上传的网盘/iCloud 进程，再复测延迟。"
elif [ "$CORP_WIFI" = 1 ]; then
  echo "  1. 先做这一项：保持公司无线不动，若访问特定服务卡顿，优先排查代理分流、网络扩展或切换手机 5G 对比。"
elif [ "$DFS_CH" = 1 ]; then
  echo "  1. 先做这一项：进路由器把 5GHz 信道从「自动/DFS(${WIFI_CH})」固定为 36、44 或 149。"
elif [ "$AWDL_SPIKE" = 1 ]; then
  echo "  1. 先做这一项：临时关闭「隔空投送（改为接收关闭）」或断开随航设备，确认网关延迟尖刺是否消失。"
elif [ "$GW_FLAG" = "RED" ] || { [ "$GW_FLAG" = "WARN" ] && [ "$IS_WIFI_IF" = 1 ]; }; then
  echo "  1. 先做这一项：原地开关 Wi-Fi 3 秒重连（排查苹果粘滞漫游），或用网线/靠近主路由对比测试一次。"
elif [ "$PROXY_WARN" = 1 ] || [ "$NETEXT_ACTIVE" = 1 ]; then
  echo "  1. 先做这一项：临时关闭系统代理/VPN 扩展，或确认已绕过局域网段（192.168.0.0/16）及国内网盘/远程桌面进程。"
else
  echo "  1. 先做这一项：打开 https://speedtest.dayai.vip 在卡顿设备/房间测一次真实上下行与单线程比值；若抓偶发跳 Ping 可跑 --watch 30。"
fi
echo "  2. 用 AI 深度排障：把上面完整输出直接发给 AI；如果你使用 Claude Code / Antigravity / Codex，可直接运行一行命令安装 WiFidoctor Skill（会自动提示安装位置和触发方法）："
echo "     curl -fsSL https://speedtest.dayai.vip/install.sh | bash"
