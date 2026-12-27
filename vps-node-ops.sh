#!/usr/bin/env bash
# vps-node-ops.sh (v6.4 - Compact High-Contrast UI + Zero-Maze Flat Menu + CLI Shortcuts + 24h Blackbox)
# Run: bash <(curl -fsSL "https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh?$(date +%s)")

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_URL="https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh"
CONF_FILE="/etc/sysctl.d/99-vps-node-ops.conf"
BAK_DIR="/etc/sysctl.d/vps-node-ops-backup"
V2BX_CONF="/etc/V2bX/config.json"
V2BX_HY2_CONF="/etc/V2bX/hy2config.yaml"
GUARD_BIN="/usr/local/sbin/vps-ops-guard.sh"
GUARD_SVC="/etc/systemd/system/vps-ops-guard.service"
GUARD_TMR="/etc/systemd/system/vps-ops-guard.timer"
GUARD_LOG="/var/log/vps-ops-blackbox.log"

# ==========================================================
# Morandi Warm Dark Palette (24-bit TrueColor — Overrides ATerminal Default Green)
# Hex: Ivory #EDEAE4 | Taupe #B8B3AA | Stone #6E6A63 | Sand #D4A373 | Sage #8FA998 | Ochre #E2B86B | Rose #D98A82
# ==========================================================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  R=$'\033[0m'
  W=$'\033[1;38;2;237;234;228m'  # #EDEAE4 Warm Ivory (Titles & Main Items)
  T=$'\033[38;2;184;179;170m'    # #B8B3AA Morandi Warm Taupe (Body & Descriptions)
  D=$'\033[38;2;110;106;99m'     # #6E6A63 Muted Stone (Subtle Hairline Dividers)
  C=$'\033[1;38;2;212;163;115m'  # #D4A373 Morandi Sand Gold (Numbers & Accents)
  B="$C"                         # Unified Sand Accent
  P="$W"                         # Unified Warm Ivory Header
  Y=$'\033[1;38;2;226;184;107m'  # #E2B86B Soft Ochre (Warnings)
  G=$'\033[1;38;2;143;169;152m'  # #8FA998 Morandi Sage (OK / Active)
  E=$'\033[1;38;2;217;138;130m'  # #D98A82 Muted Terracotta (Errors)
else
  R=""; W=""; T=""; D=""; C=""; B=""; P=""; Y=""; G=""; E=""
fi

LINE="${D}──────────────────────────────────────────────────────${R}"

sgt_now() {
  if [ -f /usr/share/zoneinfo/Asia/Singapore ]; then
    TZ="Asia/Singapore" date "${1:-+%H:%M}"
  else
    TZ="UTC-8" date "${1:-+%H:%M}"
  fi
}

ok()    { printf '  %s[正常]%s  %s%s%s\n' "$G" "$R" "$T" "$*" "$R"; }
info()  { printf '  %s[資訊]%s  %s%s%s\n' "$C" "$R" "$W" "$*" "$R"; }
done_() { printf '\n  %s[完成]%s  %s%s%s\n' "$G" "$R" "$W" "$*" "$R"; }
tip()   { printf '  %s[提示]%s  %s%s%s\n' "$Y" "$R" "$T" "$*" "$R"; }
warn()  { printf '  %s[警告]%s  %s%s%s\n' "$Y" "$R" "$Y" "$*" "$R"; }
bad()   { printf '  %s[嚴重]%s  %s%s%s\n' "$E" "$R" "$E" "$*" "$R"; }
hdr()   { printf '\n  %s%s%s\n  %s\n\n' "$W" "$*" "$R" "$LINE"; }

prompt_read() {
  local __var="$1" __prompt="$2"
  printf '%s' "$__prompt"
  IFS= read -r "$__var" || return 1
  return 0
}

pause() {
  echo ""
  local _dummy=""
  prompt_read _dummy "${C}按 Enter 返回...${R}" || true
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    printf '%s[錯誤]%s %s此操作需要 root 權限，請使用 sudo 執行。%s\n' "$E" "$R" "$T" "$R"
    return 1
  fi
  return 0
}

to_int() {
  local v="${1:-}"
  [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo "${2:-0}"
}

append_sysctl() {
  local key="$1" val="$2"
  local path="/proc/sys/${key//./\/}"
  [ -e "$path" ] && SYSCTL_CONTENT="${SYSCTL_CONTENT}
${key} = ${val}"
}

# ==========================================================
# SSH-Safe DNS Purify with Live Verification & Auto-Rollback
# ==========================================================
test_dns_ok() {
  getent hosts cloudflare.com >/dev/null 2>&1 || getent hosts google.com >/dev/null 2>&1
}

resolv_uses_stub() {
  [ -r /etc/resolv.conf ] && grep -Eq '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53([[:space:]]|$)' /etc/resolv.conf 2>/dev/null
}

apply_safe_dns() {
  require_root || return 1
  hdr "DNS 安全淨化（SSH 防斷聯 + 失敗自動回滾）"

  if command -v systemctl >/dev/null 2>&1 \
     && systemctl is-active --quiet systemd-resolved 2>/dev/null \
     && resolv_uses_stub; then
    if grep -RqiE '^[[:space:]]*DNSOverTLS[[:space:]]*=[[:space:]]*(yes|opportunistic)' \
         /etc/systemd/resolved.conf /etc/systemd/resolved.conf.d 2>/dev/null && test_dns_ok; then
      ok "系統已啟用 systemd-resolved (DoT) 且 DNS 解析正常，無需覆寫！"
      local force_dns=""
      prompt_read force_dns "${C}  仍要強制重新套用嗎？[y/N]: ${R}" || return 0
      [ "${force_dns:-N}" != "y" ] && [ "${force_dns:-N}" != "Y" ] && return 0
    fi

    mkdir -p /etc/systemd/resolved.conf.d
    local rconf="/etc/systemd/resolved.conf.d/99-vps-ops-dns.conf"
    local rbak="/tmp/vps-ops-resolved.bak.$$"
    [ -f "$rconf" ] && cp -f "$rconf" "$rbak"

    cat <<'EOF' > "$rconf"
[Resolve]
DNS=1.1.1.1#cloudflare-dns.com 8.8.8.8#dns.google
FallbackDNS=1.0.0.1 8.8.4.4
DNSOverTLS=opportunistic
EOF
    systemctl restart systemd-resolved 2>/dev/null || true
    sleep 1

    if test_dns_ok; then
      rm -f "$rbak"
      done_ "已透過 systemd-resolved 套用安全 DNS (DoT 優先 + 自動降級防斷聯)，實測解析正常！"
    else
      if [ -f "$rbak" ]; then mv -f "$rbak" "$rconf"; else rm -f "$rconf"; fi
      systemctl restart systemd-resolved 2>/dev/null || true
      warn "新 DNS 測試失敗，已自動回滾至原配置，SSH 與網路未受影響。"
    fi
    return 0
  fi

  local bak="/tmp/resolv.conf.vpsops.bak.$$"
  local was_link=0 link_target=""
  chattr -i /etc/resolv.conf 2>/dev/null || true
  if [ -L /etc/resolv.conf ]; then
    was_link=1
    link_target=$(readlink /etc/resolv.conf)
  elif [ -f /etc/resolv.conf ]; then
    cp -f /etc/resolv.conf "$bak"
  fi

  rm -f /etc/resolv.conf
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 1.0.0.1\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf

  if test_dns_ok; then
    if [ -f "$bak" ]; then
      if [ ! -f /etc/resolv.conf.vpsops.bak ]; then
        mv -f "$bak" /etc/resolv.conf.vpsops.bak
      else
        rm -f "$bak"
      fi
    fi
    # Do not chattr +i on relay-stack hosts (avoids breaking relay-init.sh which overwrites /etc/resolv.conf)
    if [ "${DET_RELAY_STACK:-0}" -eq 0 ] && [ ! -f /usr/local/sbin/relay-apply.sh ]; then
      chattr +i /etc/resolv.conf 2>/dev/null || true
      done_ "已套用並鎖定純淨 DNS (1.1.1.1 / 8.8.8.8)，實測解析正常！"
    else
      done_ "已套用純淨 DNS (1.1.1.1 / 8.8.8.8)，保留可寫權限以相容中轉腳本！"
    fi
  else
    rm -f /etc/resolv.conf
    if [ "$was_link" -eq 1 ] && [ -n "$link_target" ]; then
      ln -sf "$link_target" /etc/resolv.conf
    elif [ -f "$bak" ]; then
      mv -f "$bak" /etc/resolv.conf
    fi
    warn "新 DNS 測試失敗，已自動回滾原 /etc/resolv.conf，未影響連線。"
  fi
}

# ==========================================================
# Auto-Detect Hardware, V2bX, L4 Relay, SOCKS5 & RateGate
# ==========================================================
detect_env() {
  CPU_CORES=$(nproc 2>/dev/null || echo 1)
  RAM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 1048576)
  RAM_MB=$((RAM_KB / 1024))
  SWAP_MB=$(awk '/SwapTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
  KERNEL_VER=$(uname -r)

  CUR_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
  CUR_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
  HAS_BBR=0
  sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr" && HAS_BBR=1

  DEF_IFACE=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -z "$DEF_IFACE" ] && DEF_IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
  IFACE_MTU="1500"
  [ -n "$DEF_IFACE" ] && [ -r "/sys/class/net/${DEF_IFACE}/mtu" ] && \
    IFACE_MTU=$(to_int "$(cat "/sys/class/net/${DEF_IFACE}/mtu" 2>/dev/null)" 1500)

  SS_OUT=$(ss -tulnp 2>/dev/null || true)
  PS_COMM=$(ps -eo comm= 2>/dev/null || true)
  PS_FULL=$(ps -eo pid=,args= 2>/dev/null | awk -v me="$$" '$1 != me' || true)

  DET_V2BX=0; DET_HY2=0; DET_TCP=0
  DET_RELAY=0; DET_RELAY_STACK=0; DET_MV_RELAY=0; DET_GEMINI_RELAY=0; RELAY_TAGS=""
  DET_SOCKS5=0; SOCKS5_TAGS=""
  DET_RATEGATE=0; DET_MV_AGENT=0; DET_GUARD=0
  V2BX_CORES=""; V2BX_UDP_CNT=0; V2BX_TCP_CNT=0

  if [ -f /etc/mv-agent.json ] || [ -x /usr/local/bin/mv-agent ]; then DET_MV_AGENT=1; fi
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet vps-ops-guard.timer 2>/dev/null; then DET_GUARD=1; fi

  # 1. V2bX & proxy protocols
  if echo "$PS_COMM" | grep -qi '^V2bX$' || [ -r "$V2BX_CONF" ]; then
    DET_V2BX=1
    V2BX_UDP_CNT=$(to_int "$(echo "$SS_OUT" | grep -i 'V2bX' | grep -ci '^udp' || true)" 0)
    V2BX_TCP_CNT=$(to_int "$(echo "$SS_OUT" | grep -i 'V2bX' | grep -ci '^tcp' || true)" 0)
    [ "$V2BX_UDP_CNT" -gt 0 ] && DET_HY2=1
    [ "$V2BX_TCP_CNT" -gt 0 ] && DET_TCP=1
    if [ -r "$V2BX_CONF" ]; then
      V2BX_CORES=$(grep -Eoi '"Core"[[:space:]]*:[[:space:]]*"[^"]+"' "$V2BX_CONF" 2>/dev/null \
        | awk -F'"' '{print $4}' | sort -u | tr '\n' ',' | sed 's/,$//')
      echo "$V2BX_CORES" | grep -Eqi 'hysteria2' && DET_HY2=1
      echo "$V2BX_CORES" | grep -Eqi 'xray' && DET_TCP=1
      grep -Eqi '"NodeType"[[:space:]]*:[[:space:]]*"(hysteria2|tuic)"' "$V2BX_CONF" 2>/dev/null && DET_HY2=1
      grep -Eqi '"NodeType"[[:space:]]*:[[:space:]]*"(vless|vmess|trojan|shadowsocks)"' "$V2BX_CONF" 2>/dev/null && DET_TCP=1
    fi
  fi

  echo "$PS_COMM" | grep -Eqi '^(hysteria|hy2|tuic)' && DET_HY2=1
  echo "$SS_OUT" | grep -Eqi '^udp.*(hysteria|sing-box|xray|tuic)' && DET_HY2=1
  echo "$PS_COMM" | grep -Eqi '^(xray|v2ray|sing-box|snell|trojan|ss-server)' && DET_TCP=1

  # 2. L4 Relay Detection (relay-stack / mv-agent transit / gemini-relay / userspace relays)
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet relay-stack 2>/dev/null; then
    DET_RELAY=1; DET_RELAY_STACK=1; RELAY_TAGS="${RELAY_TAGS} relay-stack"
  elif [ -f /usr/local/sbin/relay-apply.sh ]; then
    DET_RELAY=1; DET_RELAY_STACK=1; RELAY_TAGS="${RELAY_TAGS} relay-stack"
  fi
  if [ -f /etc/mv-relay.json ] && [ ! -f /etc/mv-relay.off ]; then
    DET_RELAY=1; DET_MV_RELAY=1; RELAY_TAGS="${RELAY_TAGS} mv-relay"
  fi
  if command -v iptables >/dev/null 2>&1 && iptables -t nat -S RELAY_PREROUTING >/dev/null 2>&1; then
    DET_RELAY=1; DET_RELAY_STACK=1
    echo "$RELAY_TAGS" | grep -qw "NAT" || RELAY_TAGS="${RELAY_TAGS} NAT"
  fi
  if command -v nft >/dev/null 2>&1 && nft list table ip relay_ul >/dev/null 2>&1; then
    DET_RELAY=1; DET_RELAY_STACK=1
    echo "$RELAY_TAGS" | grep -qw "nft-ul" || RELAY_TAGS="${RELAY_TAGS} nft-ul"
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet mimivo-gemini-relay 2>/dev/null; then
    DET_RELAY=1; DET_GEMINI_RELAY=1; RELAY_TAGS="${RELAY_TAGS} gemini-relay"
  fi
  if echo "$PS_COMM" | grep -Eqi '^(realm|gost|brook|ehco|haproxy|socat)$'; then
    DET_RELAY=1; RELAY_TAGS="${RELAY_TAGS} userspace"
  fi
  if [ "$DET_RELAY" -eq 0 ] && command -v iptables >/dev/null 2>&1; then
    if iptables -t nat -S 2>/dev/null | grep -E 'DNAT' | grep -qv 'DOCKER'; then
      DET_RELAY=1; RELAY_TAGS="${RELAY_TAGS} NAT-DNAT"
    fi
  fi
  RELAY_TAGS=$(echo "$RELAY_TAGS" | sed 's/^ //')

  # 3. SOCKS5 Landing / TPROXY Forwarder Detection (mimivo-fwd / inet mimivo_fwd / TPROXY)
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet mimivo-fwd 2>/dev/null; then
    DET_SOCKS5=1; SOCKS5_TAGS="${SOCKS5_TAGS} mimivo-fwd"
  fi
  if command -v nft >/dev/null 2>&1 && nft list table inet mimivo_fwd >/dev/null 2>&1; then
    DET_SOCKS5=1
    echo "$SOCKS5_TAGS" | grep -qw "TPROXY" || SOCKS5_TAGS="${SOCKS5_TAGS} TPROXY"
  elif command -v iptables >/dev/null 2>&1 && iptables -t mangle -S 2>/dev/null | grep -qi 'TPROXY'; then
    DET_SOCKS5=1; SOCKS5_TAGS="${SOCKS5_TAGS} TPROXY"
  fi
  if [ "$DET_SOCKS5" -eq 0 ] && echo "$PS_FULL" | grep -Eqi 'mv-s5|mimivo-fwd'; then
    DET_SOCKS5=1; SOCKS5_TAGS="${SOCKS5_TAGS} fwd"
  fi
  SOCKS5_TAGS=$(echo "$SOCKS5_TAGS" | sed 's/^ //')

  # 4. Mimivo RateGate Detection (nft inet mv_rategate)
  if command -v nft >/dev/null 2>&1 && nft list table inet mv_rategate >/dev/null 2>&1; then
    DET_RATEGATE=1
  fi

  # 5. Restartable proxy services (NEVER auto-restart relay-stack, mimivo-fwd, mv-agent, or mimivo-gemini-relay)
  ACTIVE_SVCS=()
  if command -v systemctl >/dev/null 2>&1; then
    for s in V2bX realm gost sing-box xray hysteria-server snell; do
      systemctl is-active --quiet "$s" 2>/dev/null && ACTIVE_SVCS+=("$s")
    done
  fi
  ACTIVE_SVCS_STR="${ACTIVE_SVCS[*]}"
}

auto_restart_services() {
  [ "${#ACTIVE_SVCS[@]}" -eq 0 ] && return 0
  echo ""
  tip "修改緩衝後需要重啟代理服務，新連線才會生效（絕不觸碰 relay-stack / mimivo-fwd / RateGate / mv-agent）。"
  local rs=""
  prompt_read rs "${C}  立即自動重啟 (${W}${ACTIVE_SVCS_STR}${C})？[Y/n]: ${R}" || return 0
  if [ "${rs:-Y}" = "y" ] || [ "${rs:-Y}" = "Y" ]; then
    local s
    for s in "${ACTIVE_SVCS[@]}"; do
      systemctl restart "$s" 2>/dev/null || true
      if systemctl is-active --quiet "$s" 2>/dev/null; then
        done_ "已重啟 ${s} (運行正常)"
      else
        warn "${s} 重啟後未處於 active 狀態，請檢查日誌。"
      fi
    done
  fi
}

# ==========================================================
# Sysctl Conflict Detection (Includes /etc/sysctl.conf!)
# ==========================================================
SYSCTL_CONFLICT_REGEX='^[[:space:]]*net\.(core\.(rmem|wmem|default_qdisc)|ipv4\.tcp_(rmem|wmem|mem|congestion_control))'

scan_sysctl_conflicts() {
  CONFLICT_FILES=()
  SYSCTL_CONF_CONFLICT=0
  local f
  for f in /etc/sysctl.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$CONF_FILE" ] && continue
    if grep -Eqi "$SYSCTL_CONFLICT_REGEX" "$f" 2>/dev/null; then
      CONFLICT_FILES+=("$f")
    fi
  done
  if [ -f /etc/sysctl.conf ] && grep -Eqi "$SYSCTL_CONFLICT_REGEX" /etc/sysctl.conf 2>/dev/null; then
    SYSCTL_CONF_CONFLICT=1
  fi
  CONFLICT_CNT=$(( ${#CONFLICT_FILES[@]} + SYSCTL_CONF_CONFLICT ))
}

archive_conflicting_sysctls() {
  scan_sysctl_conflicts
  local ts
  ts=$(date +%Y%m%d%H%M%S)
  if [ "${#CONFLICT_FILES[@]}" -gt 0 ]; then
    mkdir -p "$BAK_DIR"
    local f
    for f in "${CONFLICT_FILES[@]}"; do
      mv -f "$f" "${BAK_DIR}/$(basename "$f").${ts}"
      done_ "已歸檔舊衝突文件: $(basename "$f")"
    done
  fi
  if [ "$SYSCTL_CONF_CONFLICT" -eq 1 ]; then
    mkdir -p "$BAK_DIR"
    cp -a /etc/sysctl.conf "${BAK_DIR}/sysctl.conf.${ts}"
    sed -i -E 's/^([[:space:]]*net\.(core\.(rmem|wmem|default_qdisc)|ipv4\.tcp_(rmem|wmem|mem|congestion_control)).*)$/# [vps-node-ops disabled] \1/I' /etc/sysctl.conf
    done_ "已備份並註釋 /etc/sysctl.conf 中的衝突網路參數（防止重啟後覆蓋）"
  fi
}

expected_buf_ceiling() {
  if [ "$RAM_MB" -le 1200 ]; then echo 8388608
  elif [ "$RAM_MB" -le 2400 ]; then echo 12582912
  elif [ "$RAM_MB" -le 4800 ]; then echo 16777216
  elif [ "$RAM_MB" -le 9600 ]; then echo 33554432
  else echo 67108864
  fi
}

# ==========================================================
# Unattended 24h Lightweight Blackbox Guard (Pure /proc, <=20KB, Zero Restart)
# ==========================================================
install_blackbox_guard() {
  require_root || return 1
  cat > "$GUARD_BIN" <<'GUARD_EOF'
#!/usr/bin/env bash
# vps-ops-guard.sh — 5-min pure /proc blackbox + safe non-restarting auto-adapt (<=20KB rolling 24h log)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STATE="/run/vps-ops-guard.state"
LOG="/var/log/vps-ops-blackbox.log"
CONF="/etc/sysctl.d/99-vps-node-ops.conf"

RAM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 1048576)
AVAIL_KB=$(awk '/MemAvailable/ {print $2}' /proc/meminfo 2>/dev/null || echo 524288)
RAM_MB=$((RAM_KB / 1024))
FREE_PCT=$((AVAIL_KB * 100 / (RAM_KB + 1)))

read -r UDP_R UDP_S < <(awk '/^Udp:/{if(n++) print $6, $7}' /proc/net/snmp 2>/dev/null || echo "0 0")
read -r TCP_O TCP_R < <(awk '/^Tcp:/{if(n++) print $11, $13}' /proc/net/snmp 2>/dev/null || echo "0 0")
UDP_R=${UDP_R:-0}; UDP_S=${UDP_S:-0}; TCP_O=${TCP_O:-0}; TCP_R=${TCP_R:-0}

CT_PCT=0; CT_M=0
if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
  CT_C=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
  CT_M=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)
  [ "$CT_M" -gt 0 ] && CT_PCT=$((CT_C * 100 / CT_M))
fi

PREV_UR=0; PREV_US=0; PREV_TO=0; PREV_TR=0
if [ -r "$STATE" ]; then
  read -r PREV_UR PREV_US PREV_TO PREV_TR < "$STATE" 2>/dev/null || true
fi
printf '%s %s %s %s\n' "$UDP_R" "$UDP_S" "$TCP_O" "$TCP_R" > "$STATE"
[ "$PREV_TO" -eq 0 ] && [ "$PREV_UR" -eq 0 ] && exit 0

D_UDP=$(( (UDP_R - PREV_UR) + (UDP_S - PREV_US) ))
[ "$D_UDP" -lt 0 ] && D_UDP=0
D_TO=$((TCP_O - PREV_TO)); [ "$D_TO" -lt 0 ] && D_TO=0
D_TR=$((TCP_R - PREV_TR)); [ "$D_TR" -lt 0 ] && D_TR=0
TCP_PCT="0.0"
[ "$D_TO" -gt 200 ] && TCP_PCT=$(awk -v r="$D_TR" -v o="$D_TO" 'BEGIN{printf "%.1f", (r*100.0)/o}')

ACTION="ok"

# Hard safety ceiling by RAM (never OOM, never restarts V2bX/relay)
if [ "$RAM_MB" -le 1200 ]; then MAX_BUF=6291456; MAX_CT=98304
elif [ "$RAM_MB" -le 2400 ]; then MAX_BUF=8388608; MAX_CT=163840
elif [ "$RAM_MB" -le 4800 ]; then MAX_BUF=16777216; MAX_CT=262144
else MAX_BUF=33554432; MAX_CT=524288
fi

CUR_RMEM=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
[[ "$CUR_RMEM" =~ ^[0-9]+$ ]] || CUR_RMEM=0
[[ "$CT_M" =~ ^[0-9]+$ ]] || CT_M=0

# 1. Safe UDP buffer step-up (+2MB, only on real kernel UDP drops & >=30% free RAM, zero service restart)
if [ "$D_UDP" -gt 50 ] && [ "$FREE_PCT" -ge 30 ] && [ "$CUR_RMEM" -gt 0 ] && [ "$CUR_RMEM" -lt "$MAX_BUF" ]; then
  NEW_BUF=$((CUR_RMEM + 2097152))
  [ "$NEW_BUF" -gt "$MAX_BUF" ] && NEW_BUF="$MAX_BUF"
  sysctl -w "net.core.rmem_max=${NEW_BUF}" "net.core.wmem_max=${NEW_BUF}" >/dev/null 2>&1 || true
  if [ -f "$CONF" ]; then
    if grep -q '^net\.core\.rmem_max' "$CONF"; then
      sed -i -E "s/^net\.core\.rmem_max[[:space:]]*=.*/net.core.rmem_max = ${NEW_BUF}/" "$CONF"
    else
      echo "net.core.rmem_max = ${NEW_BUF}" >> "$CONF"
    fi
    if grep -q '^net\.core\.wmem_max' "$CONF"; then
      sed -i -E "s/^net\.core\.wmem_max[[:space:]]*=.*/net.core.wmem_max = ${NEW_BUF}/" "$CONF"
    else
      echo "net.core.wmem_max = ${NEW_BUF}" >> "$CONF"
    fi
  fi
  CUR_RMEM="$NEW_BUF"
  ACTION="auto_buf->$((NEW_BUF / 1048576))MB"
fi

# 2. Safe Conntrack step-up (instantaneous, zero service restart)
if [ "$CT_PCT" -ge 80 ] && [ "$FREE_PCT" -ge 25 ] && [ "$CT_M" -gt 0 ] && [ "$CT_M" -lt "$MAX_CT" ]; then
  NEW_CT=$((CT_M + 32768))
  [ "$NEW_CT" -gt "$MAX_CT" ] && NEW_CT="$MAX_CT"
  sysctl -w "net.netfilter.nf_conntrack_max=${NEW_CT}" >/dev/null 2>&1 || true
  if [ -f "$CONF" ]; then
    if grep -q '^net\.netfilter\.nf_conntrack_max' "$CONF"; then
      sed -i -E "s/^net\.netfilter\.nf_conntrack_max[[:space:]]*=.*/net.netfilter.nf_conntrack_max = ${NEW_CT}/" "$CONF"
    else
      echo "net.netfilter.nf_conntrack_max = ${NEW_CT}" >> "$CONF"
    fi
  fi
  if [ "$ACTION" = "ok" ]; then
    ACTION="auto_ct->${NEW_CT}"
  else
    ACTION="${ACTION},auto_ct->${NEW_CT}"
  fi
fi

LOAD1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0")
SGT_TS=$([ -f /usr/share/zoneinfo/Asia/Singapore ] && TZ="Asia/Singapore" date '+%m-%d %H:%M' || TZ="UTC-8" date '+%m-%d %H:%M')
printf '%s udp_drop=%s tcp_retrans=%s%% ct=%s%% free_ram=%s%% load=%s buf=%sMB act=%s\n' \
  "$SGT_TS" "$D_UDP" "$TCP_PCT" "$CT_PCT" "$FREE_PCT" "$LOAD1" "$((CUR_RMEM / 1048576))" "$ACTION" >> "$LOG"

# Rolling 24h cap: max 288 lines (~18 KB), zero disk bloat
if [ -f "$LOG" ]; then
  LINES=$(wc -l < "$LOG" 2>/dev/null || echo 0)
  if [ "$LINES" -gt 288 ]; then
    tail -n 288 "$LOG" > "${LOG}.tmp" && mv -f "${LOG}.tmp" "$LOG"
  fi
fi
GUARD_EOF
  chmod 755 "$GUARD_BIN"

  cat > "$GUARD_SVC" <<EOF
[Unit]
Description=VPS Node Ops Lightweight 5-min Blackbox & Safe Auto-Adapt
After=network-online.target

[Service]
Type=oneshot
ExecStart=${GUARD_BIN}
EOF
  cat > "$GUARD_TMR" <<EOF
[Unit]
Description=Run VPS Node Ops Blackbox Guard every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s
Unit=vps-ops-guard.service

[Install]
WantedBy=timers.target
EOF
  chmod 644 "$GUARD_SVC" "$GUARD_TMR"
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now vps-ops-guard.timer >/dev/null 2>&1 || true
  "$GUARD_BIN" >/dev/null 2>&1 || true
  done_ "已啟用無人值守 24h 黑盒自適配（Debian 原生 systemd timer，每 5 分鐘讀 /proc，日誌鎖死 <=20KB，絕不踢斷用戶）"
}

remove_blackbox_guard() {
  require_root || return 1
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now vps-ops-guard.timer vps-ops-guard.service >/dev/null 2>&1 || true
  fi
  rm -f "$GUARD_TMR" "$GUARD_SVC" /etc/cron.d/vps-ops-guard "$GUARD_BIN" "$GUARD_LOG" /run/vps-ops-guard.state
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload 2>/dev/null || true
  done_ "已停用並清理無人值守黑盒巡檢。"
}

show_blackbox_summary() {
  [ -r "$GUARD_LOG" ] || return 0
  local lines max_udp max_ct min_ram adapts
  lines=$(to_int "$(wc -l < "$GUARD_LOG" 2>/dev/null)" 0)
  [ "$lines" -eq 0 ] && return 0
  max_udp=$(awk '{for(i=1;i<=NF;i++) if($i~/^udp_drop=/){split($i,a,"="); if(a[2]+0>m) m=a[2]+0}} END{print m+0}' "$GUARD_LOG")
  max_ct=$(awk '{for(i=1;i<=NF;i++) if($i~/^ct=/){split($i,a,"="); gsub(/%/,"",a[2]); if(a[2]+0>m) m=a[2]+0}} END{print m+0}' "$GUARD_LOG")
  min_ram=$(awk 'BEGIN{m=100}{for(i=1;i<=NF;i++) if($i~/^free_ram=/){split($i,a,"="); gsub(/%/,"",a[2]); if(a[2]+0<m) m=a[2]+0}} END{print m+0}' "$GUARD_LOG")
  adapts=$(to_int "$(grep -cv 'act=ok$' "$GUARD_LOG" 2>/dev/null || true)" 0)
  info "過去 24h 黑盒 (SGT, ${lines} 筆): 最大5分鐘UDP丟包=${max_udp} · Conntrack=${max_ct}% · 最低內存=${min_ram}% · 微調=${adapts}次"
  if [ "$adapts" -gt 0 ]; then
    grep -v 'act=ok$' "$GUARD_LOG" 2>/dev/null | tail -n 3 | while IFS= read -r ln; do
      printf '    %s↳ %s%s\n' "$Y" "$ln" "$R"
    done
  fi
}

# ==========================================================
# Flow 1: Old Machine Lag Diagnosis + 1-Click Fix
# ==========================================================
flow_lag_diagnosis() {
  hdr "老機卡頓深度診斷（只讀採樣 3 秒，不改動系統）"
  FIXABLE_ISSUES=0; ENV_ISSUES=0
  NEED_SYSCTL=0; NEED_CLEAN=0; NEED_FD=0; NEED_HY2_IG=0

  # Sample UDP ($6/$7), TCP ($11/$13) from /proc/net/snmp + CPU from /proc/stat in one 3s window (zero nstat collision)
  read -r UDP_R1 UDP_S1 < <(awk '/^Udp:/{if(n++) print $6, $7}' /proc/net/snmp 2>/dev/null || echo "0 0")
  read -r TCP_O1 TCP_R1 < <(awk '/^Tcp:/{if(n++) print $11, $13}' /proc/net/snmp 2>/dev/null || echo "0 0")
  read -r _ c_u1 c_n1 c_s1 c_i1 c_w1 c_q1 c_sq1 c_st1 _ < /proc/stat 2>/dev/null || true
  sleep 3
  read -r UDP_R2 UDP_S2 < <(awk '/^Udp:/{if(n++) print $6, $7}' /proc/net/snmp 2>/dev/null || echo "0 0")
  read -r TCP_O2 TCP_R2 < <(awk '/^Tcp:/{if(n++) print $11, $13}' /proc/net/snmp 2>/dev/null || echo "0 0")
  read -r _ c_u2 c_n2 c_s2 c_i2 c_w2 c_q2 c_sq2 c_st2 _ < /proc/stat 2>/dev/null || true

  UDP_R_DELTA=$(( ${UDP_R2:-0} - ${UDP_R1:-0} ))
  UDP_S_DELTA=$(( ${UDP_S2:-0} - ${UDP_S1:-0} ))
  [ "$UDP_R_DELTA" -lt 0 ] && UDP_R_DELTA=0
  [ "$UDP_S_DELTA" -lt 0 ] && UDP_S_DELTA=0
  UDP_TOT_DELTA=$((UDP_R_DELTA + UDP_S_DELTA))

  # 1. Sysctl conflicts (including /etc/sysctl.conf)
  scan_sysctl_conflicts
  CUR_RMEM=$(to_int "$(sysctl -n net.core.rmem_max 2>/dev/null)" 0)
  CUR_WMEM=$(to_int "$(sysctl -n net.core.wmem_max 2>/dev/null)" 0)

  if [ "$CONFLICT_CNT" -gt 0 ]; then
    local clist="${CONFLICT_FILES[*]}"
    [ "$SYSCTL_CONF_CONFLICT" -eq 1 ] && clist="${clist} /etc/sysctl.conf"
    warn "發現 ${CONFLICT_CNT} 個衝突 sysctl: ${clist# }"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_CLEAN=1; NEED_SYSCTL=1
  else
    ok "系統參數文件乾淨（含 /etc/sysctl.conf），無重複衝突"
  fi

  # 2. Buffer sizing check (scaled to actual RAM)
  local max_ok
  max_ok=$(expected_buf_ceiling)
  if { [ "$DET_HY2" -eq 1 ] || [ "$DET_SOCKS5" -eq 1 ]; } && [ "$CUR_RMEM" -lt 4194304 ]; then
    bad "hy2/SOCKS5 運行中但 UDP 緩衝僅 $((CUR_RMEM / 1024)) KB (< 4 MB)，極易丟包卡頓"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
  elif [ "$CUR_RMEM" -gt "$max_ok" ]; then
    warn "${RAM_MB}MB 機型單連接緩衝 $((CUR_RMEM / 1048576)) MB 偏大，高併發易排隊卡頓"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "緩衝區大小合適 (接收 $((CUR_RMEM / 1024))K / 發送 $((CUR_WMEM / 1024))K)"
  fi

  # 3. Live 3-sec UDP Rcv + Snd drops
  if [ "$UDP_TOT_DELTA" -gt 5 ]; then
    bad "3 秒內新增 UDP 丟包: 接收=${UDP_R_DELTA} / 發送=${UDP_S_DELTA} (累計 R=${UDP_R2} S=${UDP_S2}) → 需拉高緩衝並重啟服務"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "3 秒新增 UDP 丟包: ${G}接收 ${UDP_R_DELTA} / 發送 ${UDP_S_DELTA}${T} (開機累計 R=${UDP_R2} S=${UDP_S2})"
  fi

  # 4. Exact 3-sec CPU from /proc/stat
  local d_u=$(( ${c_u2:-0} - ${c_u1:-0} + ${c_n2:-0} - ${c_n1:-0} ))
  local d_s=$(( ${c_s2:-0} - ${c_s1:-0} + ${c_q2:-0} - ${c_q1:-0} + ${c_sq2:-0} - ${c_sq1:-0} ))
  local d_i=$(( ${c_i2:-0} - ${c_i1:-0} + ${c_w2:-0} - ${c_w1:-0} ))
  local d_st=$(( ${c_st2:-0} - ${c_st1:-0} ))
  local d_tot=$(( d_u + d_s + d_i + d_st ))
  if [ "$d_tot" -gt 0 ]; then
    local c_us=$(( d_u * 100 / d_tot ))
    local c_sy=$(( d_s * 100 / d_tot ))
    local c_id=$(( d_i * 100 / d_tot ))
    local c_st=$(( d_st * 100 / d_tot ))
    if [ "$c_st" -ge 5 ]; then
      bad "母雞超售搶佔 st=${c_st}% (us=${c_us}% id=${c_id}%) → 屬宿主機資源爭奪，無法靠調參消除"
      ENV_ISSUES=$((ENV_ISSUES + 1))
    elif [ "$c_id" -le 15 ]; then
      bad "CPU 接近打滿 (us=${c_us}% sy=${c_sy}% id=${c_id}%) → 建議檢查負載或升配"
      ENV_ISSUES=$((ENV_ISSUES + 1))
    else
      ok "CPU 寬裕 (空閒 ${c_id}%, 搶佔 st=${c_st}%)"
    fi
  fi

  # 5. Historical OOM
  OOM_CNT=$(dmesg 2>/dev/null | grep -ci 'out of memory\|killed process' || true)
  if [ "${OOM_CNT:-0}" -gt 0 ]; then
    warn "歷史日誌有 ${OOM_CNT} 次內存爆滿殺進程 (OOM) 紀錄，建議留意 Swap 與緩衝上限"
    ENV_ISSUES=$((ENV_ISSUES + 1))
  fi

  # 6. Live 3-sec TCP retransmits from /proc/net/snmp (zero nstat collision, RateGate-aware)
  local o_seg=$(( ${TCP_O2:-0} - ${TCP_O1:-0} ))
  local r_seg=$(( ${TCP_R2:-0} - ${TCP_R1:-0} ))
  [ "$o_seg" -lt 0 ] && o_seg=0
  [ "$r_seg" -lt 0 ] && r_seg=0
  if [ "$o_seg" -gt 50 ]; then
    R_PCT=$(awk -v r="$r_seg" -v o="$o_seg" 'BEGIN{printf "%.2f", (r*100.0)/o}')
    R_HIGH=$(awk -v r="$r_seg" -v o="$o_seg" 'BEGIN{print ((r*100.0)/o >= 3.0) ? 1 : 0}')
    if [ "$R_HIGH" -eq 1 ]; then
      if [ "$DET_RATEGATE" -eq 1 ]; then
        warn "TCP 重傳率 ${R_PCT}% (${r_seg}/${o_seg})（註：本機已開 RateGate 限速，用戶觸頂時的合法限速丟包亦會計入）"
      else
        bad "TCP 重傳率偏高 ${R_PCT}% (${r_seg}/${o_seg}) → 外部線路丟包（非本機參數故障）"
      fi
      ENV_ISSUES=$((ENV_ISSUES + 1))
    else
      ok "TCP 重傳率 ${R_PCT}% (${r_seg}/${o_seg})"
    fi
  fi

  # 7. Conntrack usage
  if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
    CT_C=$(to_int "$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)" 0)
    CT_M=$(to_int "$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)" 0)
    CT_PCT=$((CT_C * 100 / (CT_M + 1)))
    if [ "$CT_PCT" -ge 75 ]; then
      bad "轉發追蹤表 Conntrack 佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
      FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
    else
      ok "Conntrack 追蹤表佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
    fi
  elif [ "$DET_RELAY" -eq 1 ] || [ "$DET_SOCKS5" -eq 1 ]; then
    warn "偵測到中轉/SOCKS5 但 nf_conntrack 模組尚未載入"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
  fi

  # 8. L4 Relay, SOCKS5 TPROXY & RateGate health checks
  if [ "$DET_RELAY" -eq 1 ]; then
    local ip_fwd
    ip_fwd=$(to_int "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" 0)
    if [ "$ip_fwd" -ne 1 ]; then
      bad "偵測到中轉 (${RELAY_TAGS}) 但 net.ipv4.ip_forward=0，轉發已中斷！"
      FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
    else
      ok "中轉架構健康 (${RELAY_TAGS})，ip_forward=1"
    fi
    if [ "$DET_RELAY_STACK" -eq 1 ]; then
      if systemctl is-active --quiet relay-rollback.timer 2>/dev/null; then
        warn "relay-rollback.timer 仍在倒數！確認 SSH 正常後請盡快執行 systemctl stop relay-rollback.timer"
        ENV_ISSUES=$((ENV_ISSUES + 1))
      fi
      if [ -n "$DEF_IFACE" ] && command -v tc >/dev/null 2>&1; then
        if tc qdisc show dev "$DEF_IFACE" root 2>/dev/null | grep -q "htb 1:"; then
          ok "入口 HTB 總量限速 (1:10/1:20) 已掛載於 ${DEF_IFACE}"
        else
          warn "relay-stack 存在但 ${DEF_IFACE} 未掛載 HTB 限速（請檢查 relay-stack.service）"
          ENV_ISSUES=$((ENV_ISSUES + 1))
        fi
      fi
      if command -v nft >/dev/null 2>&1 && nft list table ip relay_ul >/dev/null 2>&1; then
        ok "單 IP 上載限速表 (nft ip relay_ul) 運行中"
      else
        warn "未偵測到 nft ip relay_ul，單 IP 上載限速可能未啟用"
        ENV_ISSUES=$((ENV_ISSUES + 1))
      fi
    fi
  fi

  if [ "$DET_SOCKS5" -eq 1 ]; then
    local t100_ok=0
    ip route show table 100 2>/dev/null | grep -q 'local' && t100_ok=1
    if [ "$t100_ok" -eq 1 ]; then
      ok "SOCKS5 落地轉發層 (${SOCKS5_TAGS}) 運行正常，UDP TPROXY 策略路由 (table 100) 在位"
    else
      ok "SOCKS5 落地轉發層 (${SOCKS5_TAGS}) 運行中（純 TCP 或無需 table 100）"
    fi
  fi

  if [ "$DET_RATEGATE" -eq 1 ]; then
    ok "本地限速表 (nft inet mv_rategate) 運行中，調優將完整保留規則"
  fi

  # 9. V2bX limits & hy2config.yaml check
  if [ "$DET_V2BX" -eq 1 ]; then
    V2_PID=$(pgrep -x V2bX 2>/dev/null | head -n 1 || true)
    if [ -n "$V2_PID" ] && [ -r "/proc/${V2_PID}/limits" ]; then
      FD_SOFT=$(awk '/Max open files/{print $4}' "/proc/${V2_PID}/limits" 2>/dev/null || echo 0)
      if [ "$FD_SOFT" = "unlimited" ]; then
        ok "V2bX 連接數上限充足 (unlimited)"
      elif [[ "$FD_SOFT" =~ ^[0-9]+$ ]] && [ "$FD_SOFT" -lt 65535 ]; then
        bad "V2bX 最大連接數上限僅 ${FD_SOFT} (< 65535)"
        FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_FD=1
      else
        ok "V2bX 連接數上限充足 (${FD_SOFT})"
      fi
    fi
    if [ -r "$V2BX_HY2_CONF" ] && grep -Eqi '^[[:space:]]*ignoreClientBandwidth:[[:space:]]*false([[:space:]]*(#.*)?)?$' "$V2BX_HY2_CONF" 2>/dev/null; then
      warn "hy2config.yaml 為 ignoreClientBandwidth: false (易與面板限速對撞)"
      FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_HY2_IG=1
    fi
  fi

  # 10. MTU & 24h Blackbox summary
  MTU_P=$(to_int "$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)" 0)
  if [ "$IFACE_MTU" -lt 1500 ] && [ "$MTU_P" -eq 0 ]; then
    warn "網卡 MTU=${IFACE_MTU} 且未開路徑探測，住宅寬頻易分片卡頓"
    FIXABLE_ISSUES=$((FIXABLE_ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "網卡 MTU=${IFACE_MTU} (路徑探測=${MTU_P})"
  fi
  show_blackbox_summary

  # Check if blackbox auto-raised buffer after V2bX started (needs 1 off-peak restart to take effect on existing UDP sockets)
  if [ "$DET_V2BX" -eq 1 ] && [ -f "$CONF_FILE" ] && [ -f "$GUARD_LOG" ] && grep -q 'act=auto_buf' "$GUARD_LOG" 2>/dev/null; then
    local v2_pid conf_mt proc_st
    v2_pid=$(systemctl show -p MainPID --value V2bX 2>/dev/null || true)
    if [ -n "$v2_pid" ] && [ "$v2_pid" != "0" ] && [ -d "/proc/$v2_pid" ]; then
      conf_mt=$(stat -c %Y "$CONF_FILE" 2>/dev/null || echo 0)
      proc_st=$(stat -c %Y "/proc/$v2_pid" 2>/dev/null || echo 0)
      if [ "${conf_mt:-0}" -gt "${proc_st:-0}" ]; then
        warn "黑盒已自動拉高緩衝，低峰期執行 systemctl restart V2bX 讓舊連線生效"
      fi
    fi
  fi

  echo ""
  if [ "$FIXABLE_ISSUES" -eq 0 ] && [ "$ENV_ISSUES" -eq 0 ]; then
    done_ "本機健康狀況滿分！"
    tip "若大陸用戶依然反映卡頓，請回主選單選 [5] 測三網延遲與回程線路，或改用 VLESS 對比是否被 UDP QoS。"
    return 0
  fi

  if [ "$FIXABLE_ISSUES" -eq 0 ]; then
    warn "本機參數無需修改，但發現 ${ENV_ISSUES} 項外部線路/宿主機/服務告警（請參考上方提示）。"
    return 0
  fi

  printf '%s  共找出 %s 項本機可立即修復的問題：%s\n' "$Y" "$FIXABLE_ISSUES" "$R"
  [ "$NEED_CLEAN" -eq 1 ]  && printf '  %s•%s %s自動歸檔衝突的舊參數文件（含 /etc/sysctl.conf）%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_FD" -eq 1 ]     && printf '  %s•%s %s提高 V2bX 併發連接上限至 1048576%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_HY2_IG" -eq 1 ] && printf '  %s•%s %s修正 hy2config.yaml (ignoreClientBandwidth → true)%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_SYSCTL" -eq 1 ] && printf '  %s•%s %s重算乾淨緩衝與轉發參數並自動重啟代理服務%s\n' "$P" "$R" "$T" "$R"
  echo ""
  local do_fix=""
  prompt_read do_fix "${C}  按 Enter 立即一鍵修復 (輸入 n 取消): ${R}" || return 0
  case "${do_fix:-Y}" in
    y|Y)
      require_root || return 1
      [ "$NEED_CLEAN" -eq 1 ] && archive_conflicting_sysctls
      if [ "$NEED_FD" -eq 1 ] && [ -d /etc/systemd/system ]; then
        mkdir -p /etc/systemd/system/V2bX.service.d
        printf '[Service]\nLimitNOFILE=1048576\n' > /etc/systemd/system/V2bX.service.d/limits.conf
        systemctl daemon-reload 2>/dev/null || true
        done_ "已提高 V2bX 連接上限至 1048576"
      fi
      if [ "$NEED_HY2_IG" -eq 1 ] && [ -w "$V2BX_HY2_CONF" ]; then
        [ ! -f "${V2BX_HY2_CONF}.bak" ] && cp -f "$V2BX_HY2_CONF" "${V2BX_HY2_CONF}.bak"
        sed -i -E 's/^([[:space:]]*ignoreClientBandwidth:[[:space:]]*)[Ff][Aa][Ll][Ss][Ee]/\1true/' "$V2BX_HY2_CONF"
        done_ "已修正 hy2config.yaml 為 ignoreClientBandwidth: true"
      fi
      if [ "$NEED_SYSCTL" -eq 1 ]; then
        flow_switch_mode
      else
        auto_restart_services
      fi
      ;;
    *) printf '%s  已取消修復。%s\n' "$T" "$R" ;;
  esac
}

# ==========================================================
# Flow 3: Guided Protocol / Role Switcher (hy2 <-> VLESS)
# ==========================================================
flow_switch_mode() {
  require_root || return 1
  hdr "協議與角色切換引導（一路按 Enter 即可使用推薦值）"

  DEF_ROLE=1; [ "$DET_RELAY" -eq 1 ] && DEF_ROLE=2
  printf '\n%s  [STEP 1/3]%s %s這台機器用來做什麼？%s\n' "$P" "$R" "$W" "$R"
  printf '    %s1)%s %s數據中心落地機%s  %s(ISIF / 商寬 / 一般 VPS 直連或落地)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s中轉機 / 入口機%s %s(AWS/relay-stack/mv-relay：自動開轉發與擴容追蹤表)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s3)%s %sISP 住宅寬頻%s    %s(低延遲家寬：防突發緩衝 + 防分片黑洞)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  local role_choice=""
  prompt_read role_choice "${C}  請選擇 [默認 ${DEF_ROLE}]: ${R}" || return 0
  ROLE_CHOICE="${role_choice:-$DEF_ROLE}"
  case "$ROLE_CHOICE" in 1|2|3) ;; *) ROLE_CHOICE="$DEF_ROLE" ;; esac

  DEF_PROTO=3
  [ "$DET_HY2" -eq 1 ] && [ "$DET_TCP" -eq 0 ] && DEF_PROTO=1
  [ "$DET_HY2" -eq 0 ] && [ "$DET_TCP" -eq 1 ] && DEF_PROTO=2
  [ "$DET_RELAY_STACK" -eq 1 ] && [ "$DET_V2BX" -eq 0 ] && DEF_PROTO=2
  printf '\n%s  [STEP 2/3]%s %s這台機器要跑什麼協議？%s\n' "$P" "$R" "$W" "$R"
  printf '    %s1)%s %s純 Hysteria2 / TUIC%s   %s(UDP 為主，留足 QUIC 緩衝)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s純 VLESS / Trojan / SS%s %s(TCP 為主，BBR 最佳化 / 面板機亦選此項)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s3)%s %s雙協議兼容模式%s         %s(hy2 ↔ VLESS 隨時切換免重調，最省心)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  local proto_choice=""
  prompt_read proto_choice "${C}  請選擇 [默認 ${DEF_PROTO}]: ${R}" || return 0
  PROTO_CHOICE="${proto_choice:-$DEF_PROTO}"
  case "$PROTO_CHOICE" in 1|2|3) ;; *) PROTO_CHOICE="$DEF_PROTO" ;; esac

  printf '\n%s  [STEP 3/3]%s %s這台機器的主要線路延遲？%s\n' "$P" "$R" "$W" "$R"
  printf '    %s1)%s %s低延遲 (< 100ms)%s    %s(香港 / 台灣 / 日本 / 新加坡直連)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s高延遲 (100–250ms)%s  %s(美國 / 歐洲 / 跨洋中轉 / 遠距商寬)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  local reg_choice=""
  prompt_read reg_choice "${C}  請選擇 [默認 1]: ${R}" || return 0
  REGION_CHOICE="${reg_choice:-1}"
  [ "$REGION_CHOICE" != "2" ] && REGION_CHOICE=1

  if [ "$ROLE_CHOICE" -eq 2 ] || [ "$DET_RELAY" -eq 1 ] || [ "$DET_SOCKS5" -eq 1 ]; then
    modprobe nf_conntrack 2>/dev/null || true
    if [ -d /etc/modules-load.d ]; then
      echo "nf_conntrack" > /etc/modules-load.d/vps-node-ops-conntrack.conf
    fi
  fi

  if [ "$RAM_MB" -le 1200 ]; then BASE_MAX=4194304
  elif [ "$RAM_MB" -le 2400 ]; then BASE_MAX=8388608
  elif [ "$RAM_MB" -le 4800 ]; then BASE_MAX=12582912
  elif [ "$RAM_MB" -le 9600 ]; then BASE_MAX=16777216
  else BASE_MAX=33554432
  fi
  [ "$REGION_CHOICE" -eq 2 ] && [ "$RAM_MB" -ge 3500 ] && [ "$BASE_MAX" -lt 16777216 ] && BASE_MAX=16777216
  [ "$ROLE_CHOICE" -eq 3 ] && [ "$BASE_MAX" -gt 8388608 ] && BASE_MAX=8388608

  CORE_MAX="$BASE_MAX"
  TCP_MAX="$BASE_MAX"
  [ "$PROTO_CHOICE" -eq 1 ] && [ "$TCP_MAX" -gt 4194304 ] && TCP_MAX=4194304

  local page_bytes page_kb
  page_bytes=$(getconf PAGESIZE 2>/dev/null || echo 4096)
  page_kb=$((page_bytes / 1024))
  [ "$page_kb" -lt 4 ] && page_kb=4
  TOTAL_PAGES=$((RAM_KB / page_kb))
  TCP_MEM_MIN=$((TOTAL_PAGES / 8))
  TCP_MEM_PRESSURE=$((TOTAL_PAGES * 3 / 16))
  TCP_MEM_MAX=$((TOTAL_PAGES / 4))

  if [ "$CPU_CORES" -le 2 ]; then BACKLOG=4096; SOMAXCONN=4096
  elif [ "$CPU_CORES" -le 4 ]; then BACKLOG=8192; SOMAXCONN=8192
  else BACKLOG=16384; SOMAXCONN=16384
  fi
  if [ "$ROLE_CHOICE" -eq 2 ]; then BACKLOG=$((BACKLOG * 2)); SOMAXCONN=$((SOMAXCONN * 2)); fi

  ROLE_LABEL="落地機"; [ "$ROLE_CHOICE" -eq 2 ] && ROLE_LABEL="中轉機"; [ "$ROLE_CHOICE" -eq 3 ] && ROLE_LABEL="住宅ISP"
  PROTO_LABEL="雙協議"; [ "$PROTO_CHOICE" -eq 1 ] && PROTO_LABEL="純hy2"; [ "$PROTO_CHOICE" -eq 2 ] && PROTO_LABEL="純VLESS/TCP"
  REG_LABEL="低延遲"; [ "$REGION_CHOICE" -eq 2 ] && REG_LABEL="高延遲"

  SYSCTL_CONTENT="# Generated by vps-node-ops.sh (v6.4)
# ${ROLE_LABEL} | ${PROTO_LABEL} | ${REG_LABEL} | ${CPU_CORES}C/${RAM_MB}MB | Page=${page_kb}KB"
  append_sysctl "net.core.rmem_max" "$CORE_MAX"
  append_sysctl "net.core.wmem_max" "$CORE_MAX"
  append_sysctl "net.core.rmem_default" "262144"
  append_sysctl "net.core.wmem_default" "262144"
  append_sysctl "net.core.optmem_max" "65536"
  append_sysctl "net.ipv4.tcp_rmem" "4096 87380 ${TCP_MAX}"
  append_sysctl "net.ipv4.tcp_wmem" "4096 16384 ${TCP_MAX}"
  append_sysctl "net.ipv4.tcp_mem" "${TCP_MEM_MIN} ${TCP_MEM_PRESSURE} ${TCP_MEM_MAX}"
  append_sysctl "net.ipv4.tcp_notsent_lowat" "16384"
  append_sysctl "net.ipv4.tcp_slow_start_after_idle" "0"
  append_sysctl "net.ipv4.tcp_mtu_probing" "1"
  append_sysctl "net.ipv4.tcp_fastopen" "3"
  append_sysctl "net.core.netdev_max_backlog" "$BACKLOG"
  append_sysctl "net.core.somaxconn" "$SOMAXCONN"
  append_sysctl "net.ipv4.tcp_max_syn_backlog" "$SOMAXCONN"
  append_sysctl "net.ipv4.tcp_tw_reuse" "1"
  append_sysctl "net.ipv4.tcp_fin_timeout" "15"
  append_sysctl "net.ipv4.tcp_keepalive_time" "600"
  append_sysctl "net.ipv4.tcp_keepalive_intvl" "30"
  append_sysctl "net.ipv4.tcp_keepalive_probes" "5"
  if [ "$HAS_BBR" -eq 1 ]; then
    append_sysctl "net.core.default_qdisc" "fq"
    append_sysctl "net.ipv4.tcp_congestion_control" "bbr"
  fi
  if [ "$ROLE_CHOICE" -eq 2 ] || [ "$DET_RELAY" -eq 1 ] || [ "$DET_SOCKS5" -eq 1 ]; then
    # IPv4 forwarding ONLY (do NOT set net.ipv6.conf.all.forwarding=1 to avoid breaking SLAAC RA!)
    if [ "$ROLE_CHOICE" -eq 2 ] || [ "$DET_RELAY" -eq 1 ]; then
      append_sysctl "net.ipv4.ip_forward" "1"
    fi
    CT_TARGET=$((RAM_MB * 32))
    if [ "$RAM_MB" -le 1200 ]; then
      [ "$CT_TARGET" -lt 65536 ] && CT_TARGET=65536
    else
      [ "$CT_TARGET" -lt 131072 ] && CT_TARGET=131072
    fi
    [ "$CT_TARGET" -gt 524288 ] && CT_TARGET=524288
    append_sysctl "net.netfilter.nf_conntrack_max" "$CT_TARGET"
    append_sysctl "net.netfilter.nf_conntrack_tcp_timeout_established" "1800"
    append_sysctl "net.netfilter.nf_conntrack_tcp_timeout_time_wait" "30"
    append_sysctl "net.netfilter.nf_conntrack_udp_timeout" "60"
    append_sysctl "net.netfilter.nf_conntrack_udp_timeout_stream" "120"
  fi

  archive_conflicting_sysctls
  mkdir -p /etc/sysctl.d "$BAK_DIR"
  [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "${BAK_DIR}/99-vps-node-ops.conf.$(date +%Y%m%d%H%M%S)"
  printf '%s\n' "$SYSCTL_CONTENT" > "$CONF_FILE"
  chmod 644 "$CONF_FILE"
  sysctl -p "$CONF_FILE" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true

  if [ "$ROLE_CHOICE" -ne 2 ] && [ "$DET_RELAY" -eq 0 ] && [ "$DET_SOCKS5" -eq 0 ]; then
    if ! ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -Eq '^(docker|br-|wg|tun|warp)'; then
      grep -ERq '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' /etc/sysctl.conf /etc/sysctl.d/ 2>/dev/null \
        || sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
    fi
  fi

  echo ""
  done_ "套用完成：[${ROLE_LABEL} / ${PROTO_LABEL} / ${REG_LABEL}] UDP=$((CORE_MAX / 1048576))MB, TCP=$((TCP_MAX / 1048576))MB, 隊列=${BACKLOG}"
  auto_restart_services
}

# ==========================================================
# Flow 2: New VPS Guided Wizard
# ==========================================================
flow_new_vps() {
  require_root || return 1
  hdr "新機開局一條龍（逐步確認，無需記憶任何指令）"

  tip "第 1 步：安裝系統基礎工具 (sudo / curl / wget / ping)"
  local s1=""
  prompt_read s1 "${C}  確認安裝？[Y/n]: ${R}" || return 0
  if [ "${s1:-Y}" = "y" ] || [ "${s1:-Y}" = "Y" ]; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y sudo curl wget ca-certificates iproute2 procps iputils-ping
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y sudo curl wget ca-certificates iproute procps-ng iputils
    elif command -v yum >/dev/null 2>&1; then
      yum install -y sudo curl wget ca-certificates iproute procps-ng iputils
    else
      warn "未偵測到 apt/dnf/yum，請手動安裝 curl、wget、iproute2、ping。"
    fi
  fi

  echo ""
  tip "第 2 步：設定 IPv4 優先（防 Google 跳驗證碼）+ SSH 安全版 DNS 淨化（失敗自動回滾）"
  local s2=""
  prompt_read s2 "${C}  確認套用？[Y/n]: ${R}" || return 0
  if [ "${s2:-Y}" = "y" ] || [ "${s2:-Y}" = "Y" ]; then
    touch /etc/gai.conf; sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
    echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
    done_ "已設為 IPv4 優先"
    apply_safe_dns
  fi

  echo ""
  tip "第 3 步：是否裝 XanMod + BBR v3？（跑 VLESS / 中轉建議裝；純跑 hy2 可跳過）"
  local s3=""
  prompt_read s3 "${C}  需要安裝 BBR v3 內核工具嗎？[y/N]: ${R}" || return 0
  if [ "${s3:-N}" = "y" ] || [ "${s3:-N}" = "Y" ]; then
    bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)")
    done_ "已安裝 bbr 內核工具（稍後執行 bbr 選 1 升級內核並重啟）"
  fi

  echo ""
  tip "第 4 步：安裝 V2bX 節點端（對接 Xboard；純入口中轉機可跳過）"
  local s4=""
  prompt_read s4 "${C}  立即安裝 V2bX？[Y/n]: ${R}" || return 0
  if [ "${s4:-Y}" = "y" ] || [ "${s4:-Y}" = "Y" ]; then
    local v2_tmp="/tmp/v2bx-install.$$.sh"
    if curl -fsSL "https://raw.githubusercontent.com/Sakawat-hossain/V2bX/main/V2bX-script-master/install.sh" -o "$v2_tmp"; then
      bash "$v2_tmp"
      rm -f "$v2_tmp"
    else
      warn "下載 V2bX 安裝腳本失敗，請檢查網路連線。"
    fi
  fi

  echo ""
  tip "第 5 步：自動配置最佳網絡緩衝與隊列"
  detect_env
  flow_switch_mode

  echo ""
  tip "第 6 步：是否開啟「無人值守 24h 黑盒自適配」？（每 5 分鐘讀 /proc，遇丟包自動安全升緩衝、絕不踢斷用戶）"
  local s6=""
  prompt_read s6 "${C}  開啟無人值守自適配？[Y/n]: ${R}" || return 0
  if [ "${s6:-Y}" = "y" ] || [ "${s6:-Y}" = "Y" ]; then
    install_blackbox_guard
  fi

  install_ops_alias
  show_ops_urls
}

# ==========================================================
# Flow 4: Network & IP Test Toolbox (Sub-menu)
# ==========================================================
run_china_ping() {
  hdr "中國三網實時延遲測試 (每節點 4 包)"
  if ! command -v ping >/dev/null 2>&1; then
    printf '%s[錯誤]%s %s系統未安裝 ping，請先執行 apt install -y iputils-ping%s\n' "$E" "$R" "$T" "$R"
    return 1
  fi
  local targets=(
    "上海電信|202.96.209.133"
    "廣州電信|202.96.128.86"
    "北京聯通|202.106.0.20"
    "廣州聯通|210.21.196.6"
    "上海移動|211.136.112.50"
    "廣州移動|211.136.192.6"
  )
  local item name ip out loss avg clr
  for item in "${targets[@]}"; do
    name="${item%%|*}"
    ip="${item##*|}"
    out=$(LC_ALL=C ping -c 4 -W 2 -i 0.5 "$ip" 2>/dev/null)
    loss=$(echo "$out" | grep -oE '[0-9.]+% packet loss' | head -n 1 | cut -d'%' -f1)
    avg=$(echo "$out" | awk -F'/' '/rtt|round-trip/{printf "%.1f", $5}')
    if [ -z "$avg" ] || [ "${loss:-100}" = "100" ]; then
      printf '  %s%-10s%s (%-15s) : %s逾時 / 100%% 丟包%s\n' "$W" "$name" "$R" "$ip" "$E" "$R"
    else
      clr="$G"
      awk -v a="$avg" 'BEGIN{exit !(a >= 60 && a < 150)}' && clr="$Y"
      awk -v a="$avg" 'BEGIN{exit !(a >= 150)}' && clr="$E"
      awk -v l="${loss:-0}" 'BEGIN{exit !(l > 0)}' && clr="$E"
      printf '  %s%-10s%s (%-15s) : %s平均 %6s ms%s  |  丟包 %s%%\n' \
        "$W" "$name" "$R" "$ip" "$clr" "$avg" "$R" "${loss:-0}"
    fi
  done
  show_ops_urls
}

run_speedtest() {
  hdr "雙向帶寬測速 (Cloudflare)"
  printf '  %s測速中，請稍候...%s\n' "$D" "$R"
  local dl_raw ul_raw dl ul
  dl_raw=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 12 "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null || echo 0)
  ul_raw=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | curl -sS -o /dev/null -w '%{speed_upload}' --max-time 12 --data-binary @- "https://speed.cloudflare.com/__up" 2>/dev/null || echo 0)
  dl=$(awk -v v="${dl_raw:-0}" 'BEGIN{printf "%.1f", (v*8)/1000000}')
  ul=$(awk -v v="${ul_raw:-0}" 'BEGIN{printf "%.1f", (v*8)/1000000}')
  if [ "$dl" = "0.0" ] && [ "$ul" = "0.0" ]; then
    warn "測速逾時或無法連線（請檢查 DNS 或網路）"
  else
    done_ "下載 ${G}${dl} Mbps${R}  |  上傳 ${C}${ul} Mbps${R}"
  fi
}

flow_toggle_guard() {
  if [ "$DET_GUARD" -eq 1 ]; then
    hdr "24h 黑盒巡檢（目前：運作中）"
    show_blackbox_summary
    local off_c=""
    prompt_read off_c "${Y}  要停用並清理黑盒巡檢嗎？[y/N]: ${R}" || return 0
    if [ "${off_c:-N}" = "y" ] || [ "${off_c:-N}" = "Y" ]; then
      remove_blackbox_guard
    fi
  else
    install_blackbox_guard
  fi
}

flow_network_tools() {
  while true; do
    [ -t 1 ] && clear
    hdr "網路測速與線路檢測"
    printf '  %s[1]%s  %sIP 質量檢測%s      %s原生 / 廣播 / 風險分%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[2]%s  %s中國三網 Ping%s    %s電信 · 聯通 · 移動 6 地%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[3]%s  %s三網回程線路%s     %sCN2 · 9929 · CMIN2%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[4]%s  %s雙向帶寬測速%s     %sCloudflare 50M / 10M%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[0]%s  %s返回主選單%s\n\n' "$Y" "$R" "$W" "$R"

    local tc=""
    prompt_read tc "${C}選擇 [0-4]: ${R}" || break
    case "$tc" in
      1) hdr "IP 質量檢測 (IPv4)"; bash <(curl -Ls https://IP.Check.Place) -4; pause ;;
      2) run_china_ping; pause ;;
      3)
        hdr "中國三網回程線路"
        if command -v backtrace >/dev/null 2>&1; then backtrace
        else curl -sSf https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh | sh; fi
        pause
        ;;
      4) run_speedtest; pause ;;
      0) break ;;
    esac
  done
}

flow_sys_tools() {
  while true; do
    [ -t 1 ] && clear
    hdr "系統工具與還原"
    printf '  %s[1]%s  %sSSH 安全 DNS 淨化%s   %sDoT 優先 + 自動回滾%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[2]%s  %s設定 IPv4 優先%s      %s/etc/gai.conf%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[3]%s  %s安裝 XanMod+BBRv3%s   %s內核加速別名%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[4]%s  %s安裝全域指令 ops%s    %s支援 ops check / guard%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[5]%s  %s還原默認 sysctl%s     %s自動保留中轉轉發%s\n\n' "$Y" "$R" "$W" "$R" "$T" "$R"
    printf '  %s[0]%s  %s返回主選單%s\n\n' "$Y" "$R" "$W" "$R"

    local sc=""
    prompt_read sc "${C}選擇 [0-5]: ${R}" || break
    case "$sc" in
      1) apply_safe_dns; pause ;;
      2)
        require_root && {
          touch /etc/gai.conf; sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
          echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
          done_ "已設定 IPv4 優先"
        }; pause ;;
      3)
        require_root && bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)"); pause ;;
      4) show_ops_urls; echo ""; install_ops_alias; pause ;;
      5)
        local rb=""
        prompt_read rb "${Y}確定移除本腳本調優配置並還原嗎？[y/N]: ${R}" || continue
        if [ "${rb:-N}" = "y" ] || [ "${rb:-N}" = "Y" ]; then
          if require_root; then
            rm -f "$CONF_FILE" /etc/modules-load.d/vps-node-ops-conntrack.conf
            if [ "$DET_RELAY" -eq 1 ]; then
              latest_relay_bak=$(ls -1t "${BAK_DIR}"/99-relay-tuning.conf.* 2>/dev/null | head -n 1 || true)
              if [ -n "$latest_relay_bak" ]; then
                cp -f "$latest_relay_bak" /etc/sysctl.d/99-relay-tuning.conf
                done_ "已還原中轉配置（保留 ip_forward=1）"
              else
                printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-relay-forward-keep.conf
                done_ "已保護中轉 ip_forward=1 不被關閉"
              fi
            fi
            sysctl --system >/dev/null 2>&1 || true
            done_ "已還原（部分內核參數重啟後恢復預設）"
          fi
        fi
        pause
        ;;
      0) break ;;
    esac
  done
}

install_ops_alias() {
  if [ "$(id -u)" -eq 0 ] && [ -d /usr/local/bin ]; then
    cat > /usr/local/bin/ops <<EOF
#!/usr/bin/env bash
TMP="/tmp/vps-ops-run.\$\$.sh"
if curl -fsSL --max-time 15 "${SCRIPT_URL}?\$(date +%s)" -o "\$TMP" && [ -s "\$TMP" ]; then
  bash "\$TMP" "\$@"
  rc=\$?
  rm -f "\$TMP"
  exit \$rc
else
  rm -f "\$TMP"
  printf '\033[1;31m[錯誤]\033[0m 下載腳本失敗（請檢查伺服器 DNS 或 GitHub 連線）。\n' >&2
  exit 1
fi
EOF
    chmod 755 /usr/local/bin/ops
    local rc
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
      [ -f "$rc" ] && sed -i '/^alias ops=/d' "$rc" 2>/dev/null || true
    done
    done_ "已安裝 ${Y}ops${R}（支援直達：ops check / ops guard / ops ping）"
  else
    local alias_line="alias ops='bash <(curl -fsSL \"${SCRIPT_URL}?\$(date +%s)\")'"
    local rc
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
      [ -f "$rc" ] || continue
      sed -i '/^alias ops=/d' "$rc" 2>/dev/null || true
      echo "$alias_line" >> "$rc"
    done
    done_ "已寫入快捷命令 ${Y}ops${R}"
  fi
}

show_ops_urls() {
  local pub_ip=""
  pub_ip=$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null \
        || curl -4 -fsS --max-time 4 https://icanhazip.com 2>/dev/null \
        || curl -4 -fsS --max-time 4 https://ifconfig.me 2>/dev/null \
        || echo "<伺服器IP>")
  pub_ip=$(echo "$pub_ip" | tr -d '\r\n ')
  printf '  %s本機 IP%s  %s%s%s\n' "$D" "$R" "$W" "$pub_ip" "$R"
  printf '  %sItdog%s    %shttps://www.itdog.cn/ping/%s%s\n' "$D" "$R" "$C" "$pub_ip" "$R"
}

# ==========================================================
# CLI Direct Shortcuts (Skip menus completely!)
# ==========================================================
if [ $# -gt 0 ]; then
  case "$1" in
    1|check|fix)  detect_env; flow_lag_diagnosis; exit 0 ;;
    guard|bb|on)  detect_env; install_blackbox_guard; exit 0 ;;
    guard-off|off) remove_blackbox_guard; exit 0 ;;
    ping)         run_china_ping; exit 0 ;;
    ip)           bash <(curl -Ls https://IP.Check.Place) -4; exit 0 ;;
    speed)        run_speedtest; exit 0 ;;
    ops|install)  install_ops_alias; exit 0 ;;
    -h|--help|help)
      printf '%sops 快捷用法（免進選單）:%s\n' "$W" "$R"
      printf '  %sops check%s      體檢＋24h 黑盒報告\n' "$C" "$R"
      printf '  %sops guard%s      一鍵開啟 24h 黑盒\n' "$C" "$R"
      printf '  %sops guard-off%s  停用黑盒\n' "$C" "$R"
      printf '  %sops ping%s       中國三網延遲\n' "$C" "$R"
      printf '  %sops ip%s         IP 質量檢測\n' "$C" "$R"
      printf '  %sops speed%s      雙向測速\n' "$C" "$R"
      exit 0
      ;;
  esac
fi

# ==========================================================
# Morandi Warm Dark Home Screen (Zero Green Leak, Clean Alignment, SGT)
# ==========================================================
while true; do
  detect_env
  [ -t 1 ] && clear
  NOW_SGT=$(sgt_now '+%m-%d %H:%M')

  SVC_STR="${T}無${R}"; [ -n "$ACTIVE_SVCS_STR" ] && SVC_STR="${W}${ACTIVE_SVCS_STR}${R}"
  RELAY_STR="${T}無${R}"; [ "$DET_RELAY" -eq 1 ] && RELAY_STR="${C}${RELAY_TAGS:-開}${R}"
  RG_STR="${T}無${R}"; [ "$DET_RATEGATE" -eq 1 ] && RG_STR="${C}RateGate${R}"
  GD_STR="${Y}未開啟${R}"; [ "$DET_GUARD" -eq 1 ] && GD_STR="${G}運作中${R}"

  echo ""
  printf '  %sVPS 節點運維%s  %sv6.4%s    %sSGT %s%s\n' "$W" "$R" "$C" "$R" "$T" "$NOW_SGT" "$R"
  printf '  %s\n' "$LINE"
  printf '  %s硬體%s   %s%sC / %sMB%s  %s·%s  %s%s+%s%s  %s·%s  %sMTU %s%s\n' \
    "$T" "$R" "$W" "$CPU_CORES" "$RAM_MB" "$R" "$D" "$R" "$G" "$CUR_CC" "$CUR_QDISC" "$R" "$D" "$R" "$T" "$IFACE_MTU" "$R"
  printf '  %s服務%s   %s代理%s %s  %s·%s  %s中轉%s %s  %s·%s  %s限速%s %s  %s·%s  %s黑盒%s %s\n' \
    "$T" "$R" "$T" "$R" "$SVC_STR" "$D" "$R" "$T" "$R" "$RELAY_STR" "$D" "$R" "$T" "$R" "$RG_STR" "$D" "$R" "$T" "$R" "$GD_STR"
  printf '  %s\n\n' "$LINE"
  [ "$(id -u)" -ne 0 ] && { warn "目前為非 root 執行，建議改用 sudo"; echo ""; }

  printf '  %s1)%s  %s節點體檢修復%s    %s3 秒抓卡頓與 24h 黑盒報告%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
  if [ "$DET_GUARD" -eq 1 ]; then
    printf '  %s2)%s  %s黑盒巡檢開關%s    %s運作中（按此查看或停用）%s\n\n' "$C" "$R" "$W" "$R" "$G" "$R"
  else
    printf '  %s2)%s  %s黑盒巡檢開關%s    %s未開啟（按此一鍵啟用）%s\n\n' "$C" "$R" "$W" "$R" "$Y" "$R"
  fi
  printf '  %s3)%s  %s新機開局配置%s    %sDNS · BBR v3 · V2bX · 調優%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '  %s4)%s  %s切換協議用途%s    %shy2 ↔ VLESS · 中轉 · 住宅%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '  %s5)%s  %s網路線路測速%s    %sIP 質量 · 三網 Ping · 回程%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '  %s6)%s  %s系統工具還原%s    %s安全 DNS · IPv4 · 裝 ops%s\n\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '  %s\n' "$LINE"
  printf '  %s0)%s  %s退出運維嚮導%s    %s快捷指令: ops check / ops guard%s\n\n' "$T" "$R" "$T" "$R" "$T" "$R"

  CHOICE=""
  prompt_read CHOICE "  ${C}請選擇 [0-6]: ${R}${W}" || exit 0
  printf '%s' "$R"
  case "$CHOICE" in
    1) flow_lag_diagnosis; pause ;;
    2) flow_toggle_guard; pause ;;
    3) flow_new_vps; pause ;;
    4) flow_switch_mode; pause ;;
    5) flow_network_tools ;;
    6) flow_sys_tools ;;
    0) exit 0 ;;
    *) ;;
  esac
done
