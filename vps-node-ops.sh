#!/usr/bin/env bash
# vps-node-ops.sh (v5.1 - Guided Wizard + SSH-Safe DNS Auto-Rollback)
# Run: bash <(curl -fsSL "https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh?$(date +%s)")

SCRIPT_URL="https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh"
CONF_FILE="/etc/sysctl.d/99-vps-node-ops.conf"
BAK_DIR="/etc/sysctl.d/vps-node-ops-backup"
V2BX_CONF="/etc/V2bX/config.json"
V2BX_HY2_CONF="/etc/V2bX/hy2config.yaml"

# ==========================================================
# Explicit Rich Color Palette (Overrides green-default terminals)
# ==========================================================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  R=$'\033[0m'
  W=$'\033[1;97m'      # Bright White
  T=$'\033[37m'        # Light Gray
  C=$'\033[1;96m'      # Bright Cyan
  B=$'\033[1;94m'      # Bright Blue
  P=$'\033[1;95m'      # Bright Pink
  Y=$'\033[1;93m'      # Bright Gold
  G=$'\033[1;92m'      # Bright Green
  E=$'\033[1;91m'      # Bright Red
else
  R=""; W=""; T=""; C=""; B=""; P=""; Y=""; G=""; E=""
fi

LINE="${C}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${R}"

ok()    { printf '  %s[正常]%s %s%s%s\n' "$G" "$R" "$T" "$*" "$R"; }
done_() { printf '%s[完成]%s %s%s%s\n' "$G" "$R" "$W" "$*" "$R"; }
tip()   { printf '  %s💡 %s%s\n' "$Y" "$*" "$R"; }
warn()  { printf '  %s[警告]%s %s%s%s\n' "$Y" "$R" "$W" "$*" "$R"; }
bad()   { printf '  %s[嚴重]%s %s%s%s\n' "$E" "$R" "$W" "$*" "$R"; }
hdr()   { printf '\n%s\n%s  %s%s\n%s\n' "$LINE" "$P" "$*" "$R" "$LINE"; }
pause() { echo ""; read -r -p "${C}按 Enter 返回...${R}" _; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    printf '%s[錯誤]%s %s此操作需要 root 權限，請使用 sudo 執行。%s\n' "$E" "$R" "$T" "$R"
    return 1
  fi
  return 0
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

apply_safe_dns() {
  require_root || return 1
  hdr "DNS 安全淨化（SSH 防斷聯 + 失敗自動回滾）"

  # 1. Check if systemd-resolved DoT is already configured and healthy
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    if grep -Rqi 'DNSOverTLS' /etc/systemd/resolved.conf /etc/systemd/resolved.conf.d 2>/dev/null && test_dns_ok; then
      ok "系統已啟用 systemd-resolved (DoT) 且 DNS 解析正常，無需覆寫！"
      read -r -p "${C}  仍要強制重新套用嗎？[y/N]: ${R}" force_dns
      [ "${force_dns:-N}" != "y" ] && [ "${force_dns:-N}" != "Y" ] && return 0
    fi

    # Apply via systemd-resolved drop-in (never touches networkd/SSH)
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

  # 2. Non-resolved fallback: snapshot + test + auto-rollback before chattr +i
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
    [ -f "$bak" ] && mv -f "$bak" /etc/resolv.conf.vpsops.bak
    chattr +i /etc/resolv.conf 2>/dev/null || true
    done_ "已套用並鎖定純淨 DNS (1.1.1.1 / 8.8.8.8)，實測解析正常！"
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
# Auto-Detect Hardware, V2bX & Active Proxy/Relay Services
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

  DEF_IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
  IFACE_MTU="1500"
  [ -n "$DEF_IFACE" ] && [ -r "/sys/class/net/${DEF_IFACE}/mtu" ] && \
    IFACE_MTU=$(cat "/sys/class/net/${DEF_IFACE}/mtu" 2>/dev/null || echo "1500")

  SS_OUT=$(ss -tulnp 2>/dev/null || true)
  PS_OUT=$(ps -eo comm,args 2>/dev/null || true)
  DET_V2BX=0; DET_HY2=0; DET_TCP=0; DET_RELAY=0
  V2BX_CORES=""; V2BX_UDP_CNT=0; V2BX_TCP_CNT=0

  if echo "$PS_OUT" | grep -qi 'V2bX' || [ -r "$V2BX_CONF" ]; then
    DET_V2BX=1
    V2BX_UDP_CNT=$(echo "$SS_OUT" | grep -i 'V2bX' | grep -ci '^udp' || true)
    V2BX_TCP_CNT=$(echo "$SS_OUT" | grep -i 'V2bX' | grep -ci '^tcp' || true)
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

  echo "$PS_OUT" | grep -Eqi 'hysteria|hy2|tuic' && DET_HY2=1
  echo "$SS_OUT" | grep -Eqi '^udp.*(hysteria|sing-box|xray|tuic)' && DET_HY2=1
  echo "$PS_OUT" | grep -Eqi 'xray|v2ray|sing-box|snell|trojan|ss-server|shadowsocks' && DET_TCP=1
  echo "$PS_OUT" | grep -Eqi 'realm|gost|brook|ehco|haproxy|socat' && DET_RELAY=1

  ACTIVE_SVCS=""
  if command -v systemctl >/dev/null 2>&1; then
    for s in V2bX realm gost sing-box xray hysteria-server snell; do
      systemctl is-active --quiet "$s" 2>/dev/null && ACTIVE_SVCS="${ACTIVE_SVCS} ${s}"
    done
  fi
  ACTIVE_SVCS=$(echo "$ACTIVE_SVCS" | sed 's/^ //')
}

auto_restart_services() {
  [ -z "$ACTIVE_SVCS" ] && return 0
  echo ""
  tip "修改緩衝後需要重啟代理/轉發服務，新連線才會生效。"
  read -r -p "${C}  立即自動重啟 (${W}${ACTIVE_SVCS}${C})？[Y/n]: ${R}" RS
  if [ "${RS:-Y}" = "y" ] || [ "${RS:-Y}" = "Y" ]; then
    for s in $ACTIVE_SVCS; do
      systemctl restart "$s" 2>/dev/null || true
      if systemctl is-active --quiet "$s" 2>/dev/null; then
        done_ "已重啟 ${s} (運行正常)"
      else
        warn "${s} 重啟後未處於 active 狀態，請檢查日誌。"
      fi
    done
  fi
}

scan_sysctl_conflicts() {
  CONFLICT_FILES=""; CONFLICT_CNT=0
  for f in /etc/sysctl.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$CONF_FILE" ] && continue
    if grep -Eqi '^\s*net\.(core\.(rmem|wmem)|ipv4\.tcp_(rmem|wmem|mem|congestion_control))' "$f" 2>/dev/null; then
      CONFLICT_FILES="${CONFLICT_FILES} ${f}"
      CONFLICT_CNT=$((CONFLICT_CNT + 1))
    fi
  done
}

archive_conflicting_sysctls() {
  scan_sysctl_conflicts
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    mkdir -p "$BAK_DIR"
    for f in $CONFLICT_FILES; do
      mv -f "$f" "${BAK_DIR}/$(basename "$f").$(date +%Y%m%d%H%M%S)"
      done_ "已歸檔舊衝突文件: $(basename "$f")"
    done
  fi
}

# ==========================================================
# Flow 1: Old Machine Lag Diagnosis + 1-Click Fix
# ==========================================================
flow_lag_diagnosis() {
  hdr "老機卡頓深度診斷（只讀採樣 3 秒，不改動系統）"
  ISSUES=0; NEED_SYSCTL=0; NEED_CLEAN=0; NEED_FD=0; NEED_HY2_IG=0

  UDP_R1=$(awk '/^Udp:/{if(n++) print $6}' /proc/net/snmp 2>/dev/null || echo 0)
  command -v nstat >/dev/null 2>&1 && nstat -z TcpRetransSegs TcpOutSegs >/dev/null 2>&1 || true
  sleep 3
  UDP_R2=$(awk '/^Udp:/{if(n++) print $6}' /proc/net/snmp 2>/dev/null || echo 0)
  UDP_DELTA=$(( ${UDP_R2:-0} - ${UDP_R1:-0} ))

  scan_sysctl_conflicts
  CUR_RMEM=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  CUR_WMEM=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)

  if [ "$CONFLICT_CNT" -gt 0 ]; then
    warn "發現 ${CONFLICT_CNT} 個衝突 sysctl:${CONFLICT_FILES}"
    ISSUES=$((ISSUES + 1)); NEED_CLEAN=1; NEED_SYSCTL=1
  else
    ok "系統參數文件乾淨，無重複衝突"
  fi

  if [ "$DET_HY2" -eq 1 ] && [ "$CUR_RMEM" -lt 4194304 ]; then
    bad "hy2 運行中但 UDP 緩衝僅 $((CUR_RMEM / 1024)) KB (< 4 MB)，極易丟包卡頓"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  elif [ "$RAM_MB" -le 4800 ] && [ "$CUR_RMEM" -gt 16777216 ]; then
    warn "4GB 機型單連接緩衝 $((CUR_RMEM / 1048576)) MB 偏大，高併發易排隊卡頓"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "緩衝區大小合適 (接收 $((CUR_RMEM / 1024))K / 發送 $((CUR_WMEM / 1024))K)"
  fi

  if [ "$UDP_DELTA" -gt 5 ]; then
    bad "3 秒內新增 ${UDP_DELTA} 個 UDP 丟包 (開機累計 ${UDP_R2}) → 需拉高緩衝並重啟服務"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "3 秒新增 UDP 丟包: ${G}${UDP_DELTA} 個${T} (開機累計 ${UDP_R2})"
  fi

  if command -v vmstat >/dev/null 2>&1; then
    CPU_LINE=$(vmstat 1 2 | tail -n 1)
    C_US=$(echo "$CPU_LINE" | awk '{print $13}')
    C_SY=$(echo "$CPU_LINE" | awk '{print $14}')
    C_ID=$(echo "$CPU_LINE" | awk '{print $15}')
    C_ST=$(echo "$CPU_LINE" | awk '{print $17}')
    if [ "${C_ST:-0}" -ge 5 ]; then
      bad "母雞超售搶佔 st=${C_ST}% (us=${C_US}% id=${C_ID}%)"
      ISSUES=$((ISSUES + 1))
    elif [ "${C_ID:-100}" -le 15 ]; then
      bad "CPU 接近打滿 (us=${C_US}% sy=${C_SY}% id=${C_ID}%)"
      ISSUES=$((ISSUES + 1))
    else
      ok "CPU 寬裕 (空閒 ${C_ID}%, 搶佔 st=${C_ST}%)"
    fi
  fi

  OOM_CNT=$(dmesg 2>/dev/null | grep -ci 'out of memory\|killed process' || true)
  [ "${OOM_CNT:-0}" -gt 0 ] && { bad "歷史發生 ${OOM_CNT} 次內存爆滿殺進程 (OOM)"; ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1; }

  if command -v nstat >/dev/null 2>&1; then
    R_OUT=$(nstat -z TcpRetransSegs TcpOutSegs 2>/dev/null)
    R_SEG=$(echo "$R_OUT" | awk '/TcpRetransSegs/{print $2}')
    O_SEG=$(echo "$R_OUT" | awk '/TcpOutSegs/{print $2}')
    if [ "${O_SEG:-0}" -gt 50 ]; then
      R_PCT=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{printf "%.2f", (r*100.0)/o}')
      R_HIGH=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{print ((r*100.0)/o >= 3.0) ? 1 : 0}')
      if [ "$R_HIGH" -eq 1 ]; then
        bad "TCP 重傳率偏高 ${R_PCT}% (${R_SEG}/${O_SEG}) → 外部線路丟包"
        ISSUES=$((ISSUES + 1))
      else
        ok "TCP 重傳率 ${R_PCT}% (${R_SEG}/${O_SEG})"
      fi
    fi
  fi

  if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
    CT_C=$(cat /proc/sys/net/netfilter/nf_conntrack_count)
    CT_M=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
    CT_PCT=$((CT_C * 100 / (CT_M + 1)))
    if [ "$CT_PCT" -ge 75 ]; then
      bad "轉發追蹤表 Conntrack 佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
    else
      ok "Conntrack 追蹤表佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
    fi
  fi

  if [ "$DET_V2BX" -eq 1 ]; then
    V2_PID=$(pgrep -x V2bX 2>/dev/null | head -n 1 || true)
    if [ -n "$V2_PID" ] && [ -r "/proc/${V2_PID}/limits" ]; then
      FD_SOFT=$(awk '/Max open files/{print $4}' "/proc/${V2_PID}/limits" 2>/dev/null || echo 0)
      if [ "${FD_SOFT:-0}" -lt 65535 ]; then
        bad "V2bX 最大連接數上限僅 ${FD_SOFT} (< 65535)"
        ISSUES=$((ISSUES + 1)); NEED_FD=1
      else
        ok "V2bX 連接數上限充足 (${FD_SOFT})"
      fi
    fi
    if [ -r "$V2BX_HY2_CONF" ] && grep -Eqi 'ignoreClientBandwidth:[[:space:]]*false' "$V2BX_HY2_CONF" 2>/dev/null; then
      warn "hy2config.yaml 為 ignoreClientBandwidth: false (易與面板限速對撞)"
      ISSUES=$((ISSUES + 1)); NEED_HY2_IG=1
    fi
  fi

  MTU_P=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 0)
  if [ "$IFACE_MTU" -lt 1500 ] && [ "$MTU_P" -eq 0 ]; then
    warn "網卡 MTU=${IFACE_MTU} 且未開路徑探測，住宅寬頻易分片卡頓"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "網卡 MTU=${IFACE_MTU} (路徑探測=${MTU_P})"
  fi

  echo ""
  if [ "$ISSUES" -eq 0 ]; then
    done_ "本機健康狀況滿分！"
    tip "若大陸用戶依然反映卡頓，請回主選單選 [4] 測三網延遲與回程線路，或改用 VLESS 對比是否被 UDP QoS。"
    return 0
  fi

  printf '%s  共找出 %s 項可立即修復的問題：%s\n' "$Y" "$ISSUES" "$R"
  [ "$NEED_CLEAN" -eq 1 ]  && printf '  %s•%s %s自動移走衝突的舊參數文件%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_FD" -eq 1 ]     && printf '  %s•%s %s提高 V2bX 併發連接上限至 1048576%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_HY2_IG" -eq 1 ] && printf '  %s•%s %s修正 hy2config.yaml (ignoreClientBandwidth → true)%s\n' "$P" "$R" "$T" "$R"
  [ "$NEED_SYSCTL" -eq 1 ] && printf '  %s•%s %s重算乾淨緩衝參數並自動重啟服務%s\n' "$P" "$R" "$T" "$R"
  echo ""
  read -r -p "${C}  按 Enter 立即一鍵修復 (輸入 n 取消): ${R}" DO_FIX
  case "${DO_FIX:-Y}" in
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
        cp -f "$V2BX_HY2_CONF" "${V2BX_HY2_CONF}.bak"
        sed -i 's/ignoreClientBandwidth:[[:space:]]*false/ignoreClientBandwidth: true/g' "$V2BX_HY2_CONF"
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
  printf '    %s1)%s %s數據中心落地機%s  %s(ISIF / 一般 VPS 直連或當落地)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s中轉機 / 入口機%s %s(AWS/國內轉發：自動開轉發與擴容追蹤表)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s3)%s %sISP 住宅寬頻%s    %s(家寬節點：防突發緩衝 + 防分片黑洞)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  read -r -p "${C}  請選擇 [默認 ${DEF_ROLE}]: ${R}" ROLE_CHOICE
  ROLE_CHOICE="${ROLE_CHOICE:-$DEF_ROLE}"
  case "$ROLE_CHOICE" in 1|2|3) ;; *) ROLE_CHOICE=1 ;; esac

  DEF_PROTO=3
  [ "$DET_HY2" -eq 1 ] && [ "$DET_TCP" -eq 0 ] && DEF_PROTO=1
  [ "$DET_HY2" -eq 0 ] && [ "$DET_TCP" -eq 1 ] && DEF_PROTO=2
  printf '\n%s  [STEP 2/3]%s %s這台機器要跑什麼協議？%s\n' "$P" "$R" "$W" "$R"
  printf '    %s1)%s %s純 Hysteria2 / TUIC%s   %s(UDP 為主，留足 QUIC 緩衝)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s純 VLESS / Trojan / SS%s %s(TCP 為主，BBR 最佳化)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s3)%s %s雙協議兼容模式%s         %s(hy2 ↔ VLESS 隨時切換免重調，最省心)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  read -r -p "${C}  請選擇 [默認 ${DEF_PROTO}]: ${R}" PROTO_CHOICE
  PROTO_CHOICE="${PROTO_CHOICE:-$DEF_PROTO}"
  case "$PROTO_CHOICE" in 1|2|3) ;; *) PROTO_CHOICE=3 ;; esac

  printf '\n%s  [STEP 3/3]%s %s這台機器的主要線路距離？%s\n' "$P" "$R" "$W" "$R"
  printf '    %s1)%s %s亞太短延遲%s %s(台灣 / 香港 / 日本 / 新加坡)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  printf '    %s2)%s %s歐美跨洋%s   %s(美國 / 歐洲 / 日本拉美國中轉)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
  read -r -p "${C}  請選擇 [默認 1]: ${R}" REGION_CHOICE
  REGION_CHOICE="${REGION_CHOICE:-1}"
  [ "$REGION_CHOICE" != "2" ] && REGION_CHOICE=1

  if [ "$RAM_MB" -le 1200 ]; then BASE_MAX=4194304
  elif [ "$RAM_MB" -le 2400 ]; then BASE_MAX=6291456
  elif [ "$RAM_MB" -le 4800 ]; then BASE_MAX=8388608
  elif [ "$RAM_MB" -le 9600 ]; then BASE_MAX=16777216
  else BASE_MAX=33554432
  fi
  [ "$REGION_CHOICE" -eq 2 ] && [ "$RAM_MB" -ge 3500 ] && [ "$BASE_MAX" -lt 16777216 ] && BASE_MAX=16777216
  [ "$ROLE_CHOICE" -eq 3 ] && [ "$BASE_MAX" -gt 8388608 ] && BASE_MAX=8388608

  CORE_MAX="$BASE_MAX"
  TCP_MAX="$BASE_MAX"
  [ "$PROTO_CHOICE" -eq 1 ] && [ "$TCP_MAX" -gt 4194304 ] && TCP_MAX=4194304

  TOTAL_PAGES=$((RAM_KB / 4))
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
  REG_LABEL="亞太"; [ "$REGION_CHOICE" -eq 2 ] && REG_LABEL="歐美跨洋"

  SYSCTL_CONTENT="# Generated by vps-node-ops.sh (v5.1)
# ${ROLE_LABEL} | ${PROTO_LABEL} | ${REG_LABEL} | ${CPU_CORES}C/${RAM_MB}MB"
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
  if [ "$ROLE_CHOICE" -eq 2 ]; then
    append_sysctl "net.ipv4.ip_forward" "1"
    append_sysctl "net.ipv6.conf.all.forwarding" "1"
    CT_TARGET=$((RAM_MB * 32))
    [ "$CT_TARGET" -lt 65536 ] && CT_TARGET=65536
    [ "$CT_TARGET" -gt 524288 ] && CT_TARGET=524288
    append_sysctl "net.netfilter.nf_conntrack_max" "$CT_TARGET"
    append_sysctl "net.netfilter.nf_conntrack_tcp_timeout_established" "1200"
    append_sysctl "net.netfilter.nf_conntrack_udp_timeout" "60"
    append_sysctl "net.netfilter.nf_conntrack_udp_timeout_stream" "120"
  fi

  archive_conflicting_sysctls
  mkdir -p /etc/sysctl.d "$BAK_DIR"
  [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "${BAK_DIR}/99-vps-node-ops.conf.$(date +%Y%m%d%H%M%S)"
  printf '%s\n' "$SYSCTL_CONTENT" > "$CONF_FILE"
  chmod 644 "$CONF_FILE"
  sysctl -p "$CONF_FILE" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true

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
  read -r -p "${C}  確認安裝？[Y/n]: ${R}" s1
  if [ "${s1:-Y}" = "y" ] || [ "${s1:-Y}" = "Y" ]; then
    command -v apt-get >/dev/null 2>&1 && apt-get update -y && apt-get install -y sudo curl wget ca-certificates iproute2 procps iputils-ping
  fi

  echo ""
  tip "第 2 步：設定 IPv4 優先（防 Google 跳驗證碼）+ SSH 安全版 DNS 淨化（失敗自動回滾）"
  read -r -p "${C}  確認套用？[Y/n]: ${R}" s2
  if [ "${s2:-Y}" = "y" ] || [ "${s2:-Y}" = "Y" ]; then
    touch /etc/gai.conf; sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
    echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
    done_ "已設為 IPv4 優先"
    apply_safe_dns
  fi

  echo ""
  tip "第 3 步：是否裝 XanMod + BBR v3？（跑 VLESS 建議裝；純跑 hy2 可跳過）"
  read -r -p "${C}  需要安裝 BBR v3 內核工具嗎？[y/N]: ${R}" s3
  if [ "${s3:-N}" = "y" ] || [ "${s3:-N}" = "Y" ]; then
    bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)")
    done_ "已安裝 bbr 內核工具（稍後執行 bbr 選 1 升級內核並重啟）"
  fi

  echo ""
  tip "第 4 步：安裝 V2bX 節點端（對接 Xboard）"
  read -r -p "${C}  立即安裝 V2bX？[Y/n]: ${R}" s4
  if [ "${s4:-Y}" = "y" ] || [ "${s4:-Y}" = "Y" ]; then
    wget -N "https://raw.githubusercontent.com/Sakawat-hossain/V2bX/main/V2bX-script-master/install.sh" && bash install.sh
  fi

  echo ""
  tip "第 5 步：自動配置最佳網絡緩衝與隊列"
  detect_env
  flow_switch_mode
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
  TARGETS=(
    "上海電信|202.96.209.133"
    "廣州電信|202.96.128.86"
    "北京聯通|202.106.0.20"
    "廣州聯通|210.21.196.6"
    "上海移動|211.136.112.50"
    "廣州移動|211.136.192.6"
  )
  for item in "${TARGETS[@]}"; do
    NAME="${item%%|*}"
    IP="${item##*|}"
    OUT=$(ping -c 4 -W 2 -i 0.2 "$IP" 2>/dev/null)
    LOSS=$(echo "$OUT" | grep -oE '[0-9]+% packet loss' | head -n 1 | cut -d'%' -f1)
    AVG=$(echo "$OUT" | awk -F'/' '/rtt|round-trip/{printf "%.1f", $5}')
    if [ -z "$AVG" ] || [ "${LOSS:-100}" -eq 100 ]; then
      printf '  %s%-10s%s (%-15s) : %s逾時 / 100%% 丟包%s\n' "$W" "$NAME" "$R" "$IP" "$E" "$R"
    else
      CLR="$G"
      awk -v a="$AVG" 'BEGIN{exit !(a >= 60 && a < 150)}' && CLR="$Y"
      awk -v a="$AVG" 'BEGIN{exit !(a >= 150)}' && CLR="$E"
      [ "${LOSS:-0}" -gt 0 ] && CLR="$E"
      printf '  %s%-10s%s (%-15s) : %s平均 %6s ms%s  |  丟包 %s%%\n' \
        "$W" "$NAME" "$R" "$IP" "$CLR" "$AVG" "$R" "${LOSS:-0}"
    fi
  done
  show_ops_urls
}

flow_toolbox() {
  while true; do
    [ -t 1 ] && clear
    hdr "網路與 IP 檢測工具箱"
    printf '  %s1)%s %sIP 質量簡單檢測%s         %s(原生/廣播/風險分速查)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s2)%s %sPing 中國三網延遲%s       %s(電信/聯通/移動 6 地實測 + Itdog 連結)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s3)%s %s中國三網回程線路測試%s    %s(查看是否 CN2 / 9929 / CMIN2 / 繞路)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s4)%s %s伺服器雙向帶寬測速%s      %s(Cloudflare 50MB 下載 + 10MB 上傳)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s5)%s %s系統小開關%s              %s(SSH 安全 DNS 淨化 / IPv4 優先 / 裝 BBR v3)%s\n' "$C" "$R" "$W" "$R" "$T" "$R"
    printf '  %s0)%s %s返回主選單%s\n\n' "$B" "$R" "$T" "$R"

    read -r -p "${C}請選擇檢測項目 [0-5]: ${R}" tc
    case "$tc" in
      1)
        hdr "IP 質量簡單檢測 (IPv4)"
        bash <(curl -Ls https://IP.Check.Place) -4
        pause
        ;;
      2) run_china_ping; pause ;;
      3)
        hdr "中國三網回程線路測試"
        if command -v backtrace >/dev/null 2>&1; then
          backtrace
        else
          curl -sSf https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh | sh
        fi
        pause
        ;;
      4)
        hdr "伺服器雙向帶寬測速"
        printf '  %s正在測速，請稍候...%s\n' "$T" "$R"
        DL=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 12 "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null | awk '{printf "%.1f", ($1*8)/1000000}')
        UL=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | curl -sS -o /dev/null -w '%{speed_upload}' --max-time 12 --data-binary @- "https://speed.cloudflare.com/__up" 2>/dev/null | awk '{printf "%.1f", ($1*8)/1000000}')
        done_ "下載 ${G}${DL} Mbps${R}  |  上傳 ${C}${UL} Mbps${R}"
        pause
        ;;
      5)
        hdr "系統小開關"
        printf '  %s1)%s %sSSH 安全版 DNS 淨化 (DoT 優先 + 失敗自動回滾防斷聯)%s\n' "$C" "$R" "$W" "$R"
        printf '  %s2)%s %s設定 IPv4 優先 (/etc/gai.conf)%s\n' "$C" "$R" "$W" "$R"
        printf '  %s3)%s %s安裝 XanMod + BBR v3 別名%s\n' "$C" "$R" "$W" "$R"
        printf '  %s0)%s %s返回%s\n' "$B" "$R" "$T" "$R"
        read -r -p "${C}請選擇 [0-3]: ${R}" sc
        case "$sc" in
          1) apply_safe_dns ;;
          2)
            require_root && {
              touch /etc/gai.conf; sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
              echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
              done_ "已設定 IPv4 優先"
            } ;;
          3)
            require_root && bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)") ;;
        esac
        pause
        ;;
      0) break ;;
    esac
  done
}

install_ops_alias() {
  ALIAS_LINE="alias ops='bash <(curl -fsSL \"${SCRIPT_URL}?\$(date +%s)\")'"
  for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    [ -f "$rc" ] || continue
    sed -i '/^alias ops=/d' "$rc" 2>/dev/null || true
    echo "$ALIAS_LINE" >> "$rc"
  done
  done_ "已寫入快捷命令 ${Y}ops${R}（重連 SSH 或輸入 source ~/.bashrc 後打 ops 即可啟動）"
}

show_ops_urls() {
  PUB_IP=$(curl -sS --max-time 4 https://api.ipify.org 2>/dev/null || echo "<伺服器IP>")
  echo ""
  printf '  %s本機 IP%s     : %s%s%s\n' "$B" "$R" "$W" "$PUB_IP" "$R"
  printf '  %sItdog 測延遲%s : %shttps://www.itdog.cn/ping/%s%s\n' "$B" "$R" "$C" "$PUB_IP" "$R"
  printf '  %sCloudflare%s  : %shttps://dash.cloudflare.com/%s\n' "$B" "$R" "$C" "$R"
}

# ==========================================================
# Wizard Home Screen (4 Clear Choices, Zero Clutter)
# ==========================================================
while true; do
  detect_env
  [ -t 1 ] && clear
  echo "$LINE"
  printf '  %sVPS 節點智能運維嚮導%s  %sv5.1%s\n' "$W" "$R" "$P" "$R"
  echo "$LINE"

  CC_CLR="$Y"; [ "$CUR_CC" = "bbr" ] && CC_CLR="$G"
  SVC_STR="${T}無${R}"; [ -n "$ACTIVE_SVCS" ] && SVC_STR="${G}${ACTIVE_SVCS}${R}"
  printf '  %s機器%s : %s%sC / %sMB%s  |  %s%s%s  |  %s%s+%s%s  |  %sMTU %s%s\n' \
    "$B" "$R" "$W" "$CPU_CORES" "$RAM_MB" "$R" "$T" "$KERNEL_VER" "$R" "$CC_CLR" "$CUR_CC" "$CUR_QDISC" "$R" "$T" "$IFACE_MTU" "$R"
  printf '  %s狀態%s : 服務 %s  |  %shy2=%s  TCP=%s  中轉=%s%s\n' \
    "$B" "$R" "$SVC_STR" "$T" "$DET_HY2" "$DET_TCP" "$DET_RELAY" "$R"

  printf '\n%s  請問這台機器現在要做什麼？%s\n\n' "$Y" "$R"

  printf '  %s[1]%s %s老機卡頓診斷與一鍵修復%s  %s★ 推薦%s\n' "$C" "$R" "$W" "$R" "$Y" "$R"
  printf '      %s自動抓出 UDP 丟包、舊參數衝突、V2bX 瓶頸，確認後自動修好並重啟%s\n\n' "$T" "$R"

  printf '  %s[2]%s %s新機開局一條龍%s\n' "$C" "$R" "$W" "$R"
  printf '      %s引導安裝依賴 → IPv4/安全DNS → 可選 BBR v3 → V2bX → 自動調優 → 上線網址%s\n\n' "$T" "$R"

  printf '  %s[3]%s %s切換協議或用途%s  %s(hy2 ↔ VLESS ｜ 落地 / 中轉 / 住宅寬頻)%s\n' "$C" "$R" "$W" "$R" "$P" "$R"
  printf '      %s3 步引導重算最佳緩衝與隊列，完成後自動重啟服務%s\n\n' "$T" "$R"

  printf '  %s[4]%s %s網路與 IP 檢測工具箱%s\n' "$C" "$R" "$W" "$R"
  printf '      %sIP 質量簡單檢測 / Ping 中國三網延遲 / 回程線路 / 雙向測速 / DNS開關%s\n\n' "$T" "$R"

  echo "$LINE"
  printf '  %s[9]%s %s安裝快捷命令 ops / 還原默認%s      %s[0]%s %s退出%s\n\n' "$B" "$R" "$T" "$R" "$B" "$R" "$T" "$R"

  read -r -p "${C}請輸入編號 [0-4 / 9]: ${R}" CHOICE
  case "$CHOICE" in
    1) flow_lag_diagnosis; pause ;;
    2) flow_new_vps; pause ;;
    3) flow_switch_mode; pause ;;
    4) flow_toolbox ;;
    9)
      hdr "快捷指令與還原"
      show_ops_urls
      echo ""
      read -r -p "${C}  安裝快捷指令 ops (以後打 ops 即可打開)? [Y/n]: ${R}" al
      [ "${al:-Y}" = "y" ] || [ "${al:-Y}" = "Y" ] && install_ops_alias
      read -r -p "${Y}  需要移除本腳本調優配置並還原嗎? [y/N]: ${R}" rb
      if [ "${rb:-N}" = "y" ] || [ "${rb:-N}" = "Y" ]; then
        require_root && rm -f "$CONF_FILE" && sysctl --system >/dev/null 2>&1 && done_ "已移除並還原系統配置"
      fi
      pause
      ;;
    0) exit 0 ;;
    *) ;;
  esac
done
