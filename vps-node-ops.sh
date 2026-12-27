#!/usr/bin/env bash
# vps-node-ops.sh (v4.0 - Simple & Automated Edition)
# Run: bash <(curl -fsSL "https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh?$(date +%s)")

SCRIPT_URL="https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/refs/heads/main/vps-node-ops.sh"
CONF_FILE="/etc/sysctl.d/99-vps-node-ops.conf"
BAK_DIR="/etc/sysctl.d/vps-node-ops-backup"
V2BX_CONF="/etc/V2bX/config.json"
V2BX_HY2_CONF="/etc/V2bX/hy2config.yaml"

# ==========================================================
# Clean ANSI Colors
# ==========================================================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  R=$'\033[0m'
  D=$'\033[2m'
  W=$'\033[1;37m'
  C=$'\033[1;36m'
  G=$'\033[1;32m'
  Y=$'\033[1;33m'
  E=$'\033[1;31m'
  M=$'\033[1;35m'
else
  R=""; D=""; W=""; C=""; G=""; Y=""; E=""; M=""
fi

ok()    { printf '  %s[正常]%s %s\n' "$G" "$R" "$*"; }
done_() { printf '%s[完成]%s %s\n' "$G" "$R" "$*"; }
info()  { printf '%s[資訊]%s %s\n' "$C" "$R" "$*"; }
warn()  { printf '  %s[警告]%s %s\n' "$Y" "$R" "$*"; }
bad()   { printf '  %s[嚴重]%s %s\n' "$E" "$R" "$*"; }
hdr()   { printf '\n%s━━ %s ━━%s\n' "$C" "$*" "$R"; }
pause() { echo ""; read -r -p "${D}按 Enter 返回主選單...${R}" _; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    printf '%s[錯誤]%s 需要 root 權限，請使用 sudo 執行。\n' "$E" "$R"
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

  # Detect active systemd proxy/relay services for auto-restart
  ACTIVE_SVCS=""
  if command -v systemctl >/dev/null 2>&1; then
    for s in V2bX realm gost sing-box xray hysteria-server snell; do
      if systemctl is-active --quiet "$s" 2>/dev/null; then
        ACTIVE_SVCS="${ACTIVE_SVCS} ${s}"
      fi
    done
  fi
  ACTIVE_SVCS=$(echo "$ACTIVE_SVCS" | sed 's/^ //')
}

# ==========================================================
# Auto-Restart Active Proxy/Relay Services
# ==========================================================
auto_restart_services() {
  [ -z "$ACTIVE_SVCS" ] && return 0
  echo ""
  read -r -p "${C}是否自動重啟服務 (${W}${ACTIVE_SVCS}${C}) 讓新緩衝立即生效？[Y/n]: ${R}" RS
  RS="${RS:-Y}"
  if [ "$RS" = "y" ] || [ "$RS" = "Y" ]; then
    for s in $ACTIVE_SVCS; do
      systemctl restart "$s" 2>/dev/null || true
      if systemctl is-active --quiet "$s" 2>/dev/null; then
        done_ "已重啟 ${s} (運行正常)"
      else
        printf '%s[警告]%s %s 重啟後未處於 active 狀態，請檢查日誌。\n' "$Y" "$R" "$s"
      fi
    done
  fi
}

# ==========================================================
# Conflict Scan & Silent Clean
# ==========================================================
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
      done_ "已歸檔衝突文件: $(basename "$f")"
    done
  fi
}

# ==========================================================
# 1. Deep Lag Diagnosis (Live Delta + 1-Confirm Auto-Fix)
# ==========================================================
run_deep_diagnosis() {
  hdr "節點深度卡頓診斷 (只讀採樣 3 秒...)"
  ISSUES=0; NEED_SYSCTL=0; NEED_CLEAN=0; NEED_FD=0; NEED_HY2_IG=0

  # Snapshot UDP + TCP before 3-sec sample
  UDP_R1=$(awk '/^Udp:/{if(n++) print $6}' /proc/net/snmp 2>/dev/null || echo 0)
  command -v nstat >/dev/null 2>&1 && nstat -z TcpRetransSegs TcpOutSegs >/dev/null 2>&1 || true
  sleep 3
  UDP_R2=$(awk '/^Udp:/{if(n++) print $6}' /proc/net/snmp 2>/dev/null || echo 0)
  UDP_DELTA=$(( ${UDP_R2:-0} - ${UDP_R1:-0} ))

  # 1) Sysctl conflicts & buffers
  scan_sysctl_conflicts
  CUR_RMEM=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  CUR_WMEM=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    warn "發現 ${CONFLICT_CNT} 個衝突 sysctl:${CONFLICT_FILES}"
    ISSUES=$((ISSUES + 1)); NEED_CLEAN=1; NEED_SYSCTL=1
  else
    ok "無衝突 sysctl 文件"
  fi

  if [ "$DET_HY2" -eq 1 ] && [ "$CUR_RMEM" -lt 4194304 ]; then
    bad "hy2 運行中但 rmem_max 僅 $((CUR_RMEM / 1024)) KB (< 4 MB)"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  elif [ "$RAM_MB" -le 4800 ] && [ "$CUR_RMEM" -gt 16777216 ]; then
    warn "4GB 機型 rmem_max=$((CUR_RMEM / 1048576)) MB 偏大，高併發易卡頓"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "緩衝區正常 (rmem=$((CUR_RMEM / 1024))K / wmem=$((CUR_WMEM / 1024))K)"
  fi

  # 2) Live 3-sec UDP drop delta (no false alarm from old history!)
  if [ "$UDP_DELTA" -gt 5 ]; then
    bad "3 秒內新增 ${UDP_DELTA} 個 UDP 接收丟包 (開機累計 ${UDP_R2}) → 緩衝不足或服務未重啟！"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "3 秒新增 UDP 丟包: ${UDP_DELTA} 個 ${D}(開機累計 ${UDP_R2})${R}"
  fi

  # 3) CPU Steal & OOM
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
      ok "CPU 寬裕 (us=${C_US}% sy=${C_SY}% id=${C_ID}% st=${C_ST}%)"
    fi
  fi
  OOM_CNT=$(dmesg 2>/dev/null | grep -ci 'out of memory\|killed process' || true)
  [ "${OOM_CNT:-0}" -gt 0 ] && { bad "發現 ${OOM_CNT} 次 OOM 殺進程記錄"; ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1; }

  # 4) Live TCP retransmit & Conntrack
  if command -v nstat >/dev/null 2>&1; then
    R_OUT=$(nstat -z TcpRetransSegs TcpOutSegs 2>/dev/null)
    R_SEG=$(echo "$R_OUT" | awk '/TcpRetransSegs/{print $2}')
    O_SEG=$(echo "$R_OUT" | awk '/TcpOutSegs/{print $2}')
    if [ "${O_SEG:-0}" -gt 50 ]; then
      R_PCT=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{printf "%.2f", (r*100.0)/o}')
      R_HIGH=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{print ((r*100.0)/o >= 3.0) ? 1 : 0}')
      if [ "$R_HIGH" -eq 1 ]; then
        bad "TCP 重傳率 ${R_PCT}% (${R_SEG}/${O_SEG}) → 外部線路丟包"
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
      bad "Conntrack 佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
    else
      ok "Conntrack 佔用 ${CT_PCT}% (${CT_C}/${CT_M})"
    fi
  fi

  # 5) V2bX FD & hy2 ignoreClientBandwidth
  if [ "$DET_V2BX" -eq 1 ]; then
    V2_PID=$(pgrep -x V2bX 2>/dev/null | head -n 1 || true)
    if [ -n "$V2_PID" ] && [ -r "/proc/${V2_PID}/limits" ]; then
      FD_SOFT=$(awk '/Max open files/{print $4}' "/proc/${V2_PID}/limits" 2>/dev/null || echo 0)
      if [ "${FD_SOFT:-0}" -lt 65535 ]; then
        bad "V2bX LimitNOFILE 僅 ${FD_SOFT} (< 65535)"
        ISSUES=$((ISSUES + 1)); NEED_FD=1
      else
        ok "V2bX 文件描述符充足 (${FD_SOFT})"
      fi
    fi
    if [ -r "$V2BX_HY2_CONF" ] && grep -Eqi 'ignoreClientBandwidth:[[:space:]]*false' "$V2BX_HY2_CONF" 2>/dev/null; then
      warn "hy2config.yaml 為 ignoreClientBandwidth: false (易與面板限速對撞)"
      ISSUES=$((ISSUES + 1)); NEED_HY2_IG=1
    fi
  fi

  # 6) MTU
  MTU_P=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 0)
  if [ "$IFACE_MTU" -lt 1500 ] && [ "$MTU_P" -eq 0 ]; then
    warn "MTU=${IFACE_MTU} 且未開 tcp_mtu_probing"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL=1
  else
    ok "網卡 MTU=${IFACE_MTU}, tcp_mtu_probing=${MTU_P}"
  fi

  echo ""
  if [ "$ISSUES" -eq 0 ]; then
    done_ "本機所有項目皆正常！若仍卡頓，請選 7 測三網回程或排查大陸 UDP QoS。"
    return 0
  fi

  printf '%s共發現 %s 項可優化問題：%s\n' "$Y" "$ISSUES" "$R"
  [ "$NEED_CLEAN" -eq 1 ]  && echo "  • 自動歸檔衝突 sysctl 文件"
  [ "$NEED_FD" -eq 1 ]     && echo "  • 提高 V2bX LimitNOFILE 至 1048576"
  [ "$NEED_HY2_IG" -eq 1 ] && echo "  • 將 hy2config.yaml 改為 ignoreClientBandwidth: true"
  [ "$NEED_SYSCTL" -eq 1 ] && echo "  • 套用自適應單一乾淨 sysctl 並自動重啟服務"
  echo ""
  read -r -p "${C}按 Y 一鍵自動修復 (Enter 默認修復 / n 略過): ${R}" DO_FIX
  DO_FIX="${DO_FIX:-Y}"
  case "$DO_FIX" in
    y|Y)
      require_root || return 1
      [ "$NEED_CLEAN" -eq 1 ] && archive_conflicting_sysctls
      if [ "$NEED_FD" -eq 1 ] && [ -d /etc/systemd/system ]; then
        mkdir -p /etc/systemd/system/V2bX.service.d
        printf '[Service]\nLimitNOFILE=1048576\n' > /etc/systemd/system/V2bX.service.d/limits.conf
        systemctl daemon-reload 2>/dev/null || true
        done_ "已提高 V2bX LimitNOFILE 至 1048576"
      fi
      if [ "$NEED_HY2_IG" -eq 1 ] && [ -w "$V2BX_HY2_CONF" ]; then
        cp -f "$V2BX_HY2_CONF" "${V2BX_HY2_CONF}.bak"
        sed -i 's/ignoreClientBandwidth:[[:space:]]*false/ignoreClientBandwidth: true/g' "$V2BX_HY2_CONF"
        done_ "已修改 hy2config.yaml 為 ignoreClientBandwidth: true"
      fi
      if [ "$NEED_SYSCTL" -eq 1 ]; then
        run_tuning
      else
        auto_restart_services
      fi
      ;;
    *) info "已略過修復。" ;;
  esac
}

# ==========================================================
# 2. Streamlined 3-Click Adaptive Tuner + Auto-Restart
# ==========================================================
run_tuning() {
  require_root || return 1
  hdr "網絡調優 (3 步完成，一路按 Enter 即用推薦值)"

  DEF_ROLE=1; [ "$DET_RELAY" -eq 1 ] && DEF_ROLE=2
  printf '  %s角色%s: %s1)%s落地機  %s2)%s中轉機  %s3)%s住宅ISP\n' "$D" "$R" "$W" "$R" "$W" "$R" "$W" "$R"
  read -r -p "${C}  選擇角色 [默認 ${DEF_ROLE}]: ${R}" ROLE_CHOICE
  ROLE_CHOICE="${ROLE_CHOICE:-$DEF_ROLE}"
  case "$ROLE_CHOICE" in 1|2|3) ;; *) ROLE_CHOICE=1 ;; esac

  DEF_PROTO=3
  [ "$DET_HY2" -eq 1 ] && [ "$DET_TCP" -eq 0 ] && DEF_PROTO=1
  [ "$DET_HY2" -eq 0 ] && [ "$DET_TCP" -eq 1 ] && DEF_PROTO=2
  printf '  %s協議%s: %s1)%s純hy2  %s2)%s純VLESS/TCP  %s3)%s雙協議兼容\n' "$D" "$R" "$W" "$R" "$W" "$R" "$W" "$R"
  read -r -p "${C}  選擇協議 [默認 ${DEF_PROTO}]: ${R}" PROTO_CHOICE
  PROTO_CHOICE="${PROTO_CHOICE:-$DEF_PROTO}"
  case "$PROTO_CHOICE" in 1|2|3) ;; *) PROTO_CHOICE=3 ;; esac

  printf '  %s地區%s: %s1)%s亞太(台/港/日/新)  %s2)%s歐美跨洋(含日拉美)\n' "$D" "$R" "$W" "$R" "$W" "$R"
  read -r -p "${C}  選擇地區 [默認 1]: ${R}" REGION_CHOICE
  REGION_CHOICE="${REGION_CHOICE:-1}"
  [ "$REGION_CHOICE" != "2" ] && REGION_CHOICE=1

  # Auto-compute safe caps from RAM + Role + Proto + Region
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

  ROLE_LABEL="Landing"; [ "$ROLE_CHOICE" -eq 2 ] && ROLE_LABEL="Relay"; [ "$ROLE_CHOICE" -eq 3 ] && ROLE_LABEL="ISP-Home"
  PROTO_LABEL="Dual"; [ "$PROTO_CHOICE" -eq 1 ] && PROTO_LABEL="hy2"; [ "$PROTO_CHOICE" -eq 2 ] && PROTO_LABEL="VLESS/TCP"
  REG_LABEL="APAC"; [ "$REGION_CHOICE" -eq 2 ] && REG_LABEL="US/EU"

  SYSCTL_CONTENT="# Generated by vps-node-ops.sh (v4.0)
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
  done_ "已套用 [${ROLE_LABEL} | ${PROTO_LABEL} | ${REG_LABEL}]：UDP/Core=$((CORE_MAX / 1048576))MB, TCP=$((TCP_MAX / 1048576))MB, 隊列=${BACKLOG}"
  auto_restart_services
}

# ==========================================================
# 3-9. Built-in Utilities (SOP, DNS, IPv4, Speedtest, Route, BBR, Alias)
# ==========================================================
run_dns_purify() {
  require_root || return 1
  hdr "DNS 淨化 (bbr #5)"
  printf '  %s1)%s 國外純淨 (1.1.1.1 + 8.8.8.8)   %s2)%s 國內 (223.5.5.5 + 119.29.29.29)   %s3)%s 解鎖還原\n' "$W" "$R" "$W" "$R" "$W" "$R"
  read -r -p "${C}請選擇 [1-3，0返回]: ${R}" dc
  case "$dc" in
    1|2)
      chattr -i /etc/resolv.conf 2>/dev/null || true
      [ -f /etc/resolv.conf ] && [ ! -f /etc/resolv.conf.vpsops.bak ] && cp -f /etc/resolv.conf /etc/resolv.conf.vpsops.bak
      rm -f /etc/resolv.conf
      if [ "$dc" = "1" ]; then
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf
      else
        printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf
      fi
      chattr +i /etc/resolv.conf 2>/dev/null || true
      done_ "已鎖定 /etc/resolv.conf"
      ;;
    3)
      chattr -i /etc/resolv.conf 2>/dev/null || true
      [ -f /etc/resolv.conf.vpsops.bak ] && mv -f /etc/resolv.conf.vpsops.bak /etc/resolv.conf
      done_ "已解鎖並還原 /etc/resolv.conf"
      ;;
  esac
}

run_ipv4_priority() {
  require_root || return 1
  hdr "IPv4 / IPv6 優先級 (bbr #7)"
  printf '  %s1)%s IPv4 優先 (推薦)   %s2)%s 恢復默認 (IPv6 優先)\n' "$W" "$R" "$W" "$R"
  read -r -p "${C}請選擇 [默認 1]: ${R}" ic
  ic="${ic:-1}"
  if [ "$ic" = "1" ]; then
    touch /etc/gai.conf
    sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
    echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
    done_ "已設定 IPv4 優先"
  elif [ "$ic" = "2" ]; then
    [ -f /etc/gai.conf ] && sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
    done_ "已恢復默認優先級"
  fi
}

run_speedtest() {
  hdr "雙向帶寬測速 (bbr #20)"
  command -v curl >/dev/null 2>&1 || { printf '%s[錯誤]%s 缺少 curl\n' "$E" "$R"; return 1; }
  info "正在測試下載 (50MB) + 上傳 (10MB)..."
  DL=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 12 "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null | awk '{printf "%.1f", ($1*8)/1000000}')
  UL=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | curl -sS -o /dev/null -w '%{speed_upload}' --max-time 12 --data-binary @- "https://speed.cloudflare.com/__up" 2>/dev/null | awk '{printf "%.1f", ($1*8)/1000000}')
  done_ "下載 ${W}${DL} Mbps${R}  |  上傳 ${W}${UL} Mbps${R}"
}

run_return_route() {
  hdr "中國三網回程路由 (bbr #24: backtrace)"
  if command -v backtrace >/dev/null 2>&1; then
    backtrace
  else
    curl -sSf https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh | sh
  fi
}

run_bbr_v3() {
  require_root || return 1
  hdr "安裝 XanMod + BBR v3 別名 (bbr #1)"
  bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)")
  done_ "已安裝 bbr 別名（執行 source ~/.bashrc 後輸入 bbr 選 1 安裝內核並重啟）"
}

install_ops_alias() {
  ALIAS_LINE="alias ops='bash <(curl -fsSL \"${SCRIPT_URL}?\$(date +%s)\")'"
  for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    [ -f "$rc" ] || continue
    sed -i '/^alias ops=/d' "$rc" 2>/dev/null || true
    echo "$ALIAS_LINE" >> "$rc"
  done
  done_ "已寫入快捷指令 ${W}ops${R}！重連 SSH 或執行 source ~/.bashrc 後直接輸入 ${W}ops${R} 即可啟動。"
}

show_ops_urls() {
  PUB_IP=$(curl -sS --max-time 4 https://api.ipify.org 2>/dev/null || echo "<伺服器IP>")
  hdr "上線網址與收尾清單"
  printf '  本機 IP     : %s%s%s\n' "$W" "$PUB_IP" "$R"
  printf '  Itdog 延遲  : %shttps://www.itdog.cn/ping/%s%s\n' "$C" "$PUB_IP" "$R"
  printf '  Cloudflare  : %shttps://dash.cloudflare.com/%s\n' "$C" "$R"
}

run_new_vps_sop() {
  require_root || return 1
  hdr "新機開局一鍵 SOP"
  read -r -p "${C}1) 安裝基礎依賴 (sudo curl wget iproute2 procps)? [Y/n]: ${R}" s1
  if [ "${s1:-Y}" = "y" ] || [ "${s1:-Y}" = "Y" ]; then
    command -v apt-get >/dev/null 2>&1 && apt-get update -y && apt-get install -y sudo curl wget ca-certificates iproute2 procps
  fi
  read -r -p "${C}2) 設定 IPv4 優先 + 鎖定純淨 DNS (1.1.1.1/8.8.8.8)? [Y/n]: ${R}" s2
  if [ "${s2:-Y}" = "y" ] || [ "${s2:-Y}" = "Y" ]; then
    touch /etc/gai.conf; sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
    echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
    chattr -i /etc/resolv.conf 2>/dev/null || true
    [ -f /etc/resolv.conf ] && [ ! -f /etc/resolv.conf.vpsops.bak ] && cp -f /etc/resolv.conf /etc/resolv.conf.vpsops.bak
    rm -f /etc/resolv.conf
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf
    chattr +i /etc/resolv.conf 2>/dev/null || true
    done_ "已設定 IPv4 優先並鎖定 DNS"
  fi
  read -r -p "${C}3) 安裝 XanMod BBR v3 別名 (VLESS 用，純 hy2 選 n)? [y/N]: ${R}" s3
  [ "${s3:-N}" = "y" ] || [ "${s3:-N}" = "Y" ] && run_bbr_v3
  read -r -p "${C}4) 立即安裝 V2bX? [Y/n]: ${R}" s4
  if [ "${s4:-Y}" = "y" ] || [ "${s4:-Y}" = "Y" ]; then
    wget -N "https://raw.githubusercontent.com/Sakawat-hossain/V2bX/main/V2bX-script-master/install.sh" && bash install.sh
  fi
  detect_env
  run_tuning
  install_ops_alias
  show_ops_urls
}

# ==========================================================
# Main Menu Loop (Clean, Fast, Never Exits Unexpectedly)
# ==========================================================
while true; do
  detect_env
  [ -t 1 ] && clear
  printf '%s╭──────────────────────────────────────────────────╮%s\n' "$C" "$R"
  printf '%s│%s  %sVPS 節點運維工具%s  %sv4.0%s  %s(輸入 ops 隨時啟動)%s       %s│%s\n' "$C" "$R" "$W" "$R" "$M" "$R" "$D" "$R" "$C" "$R"
  printf '%s╰──────────────────────────────────────────────────╯%s\n' "$C" "$R"

  CC_CLR="$Y"; [ "$CUR_CC" = "bbr" ] && CC_CLR="$G"
  SVC_STR="${D}無${R}"; [ -n "$ACTIVE_SVCS" ] && SVC_STR="${G}${ACTIVE_SVCS}${R}"
  printf '  %s系統%s: %sC/%sMB | %s | %s%s+%s%s | MTU %s\n' "$D" "$R" "$CPU_CORES" "$RAM_MB" "$KERNEL_VER" "$CC_CLR" "$CUR_CC" "$CUR_QDISC" "$R" "$IFACE_MTU"
  printf '  %s服務%s: %s  %s(hy2=%s, TCP=%s, 中轉=%s)%s\n' "$D" "$R" "$SVC_STR" "$D" "$DET_HY2" "$DET_TCP" "$DET_RELAY" "$R"

  printf '\n%s[核心操作]%s\n' "$C" "$R"
  printf '  %s1)%s 卡頓深度診斷 + 一鍵修復      %s★ 老機首選%s\n' "$W" "$R" "$Y" "$R"
  printf '  %s2)%s 3 步極速調優 / 切換模式      %s(落地/中轉/住宅ISP + 自動重啟)%s\n' "$W" "$R" "$D" "$R"
  printf '  %s3)%s 新機開局一鍵 SOP             %s(依賴→IPv4/DNS→V2bX→調優→網址)%s\n' "$W" "$R" "$D" "$R"

  printf '\n%s[常用工具]%s\n' "$C" "$R"
  printf '  %s4)%s DNS 淨化  %s(bbr#5)%s      %s5)%s IPv4 優先  %s(bbr#7)%s\n' "$W" "$R" "$D" "$R" "$W" "$R" "$D" "$R"
  printf '  %s6)%s 雙向測速  %s(bbr#20)%s     %s7)%s 三網回程   %s(bbr#24)%s\n' "$W" "$R" "$D" "$R" "$W" "$R" "$D" "$R"
  printf '  %s8)%s 裝 BBR v3 %s(bbr#1)%s      %s9)%s 裝快捷命令 %sops%s / 上線網址\n' "$W" "$R" "$D" "$R" "$W" "$R" "$G" "$R"
  printf '  %s0)%s 退出\n\n' "$D" "$R"

  read -r -p "${C}請輸入編號 [0-9]: ${R}" CHOICE
  case "$CHOICE" in
    1) run_deep_diagnosis; pause ;;
    2) run_tuning; pause ;;
    3) run_new_vps_sop; pause ;;
    4) run_dns_purify; pause ;;
    5) run_ipv4_priority; pause ;;
    6) run_speedtest; pause ;;
    7) run_return_route; pause ;;
    8) run_bbr_v3; pause ;;
    9)
      show_ops_urls
      echo ""
      read -r -p "${C}安裝快捷指令 ops (以後打 ops 就能打開)? [Y/n]: ${R}" al
      [ "${al:-Y}" = "y" ] || [ "${al:-Y}" = "Y" ] && install_ops_alias
      read -r -p "${Y}需要移除本腳本 sysctl 配置並還原嗎? [y/N]: ${R}" rb
      if [ "${rb:-N}" = "y" ] || [ "${rb:-N}" = "Y" ]; then
        require_root && rm -f "$CONF_FILE" && sysctl --system >/dev/null 2>&1 && done_ "已移除並還原"
      fi
      pause
      ;;
    0) exit 0 ;;
    *) ;;
  esac
done
