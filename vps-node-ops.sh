#!/usr/bin/env bash
# vps-node-ops.sh (v3.2 - Styled UI)
# All-in-one VPS Provisioning, V2bX/Xboard Lag Diagnostics, and Network Ops Tool.
# Run: bash <(curl -fsSL "https://raw.githubusercontent.com/yauhim143-debug/vps-node-ops/main/vps-node-ops.sh")

CONF_FILE="/etc/sysctl.d/99-vps-node-ops.conf"
BAK_DIR="/etc/sysctl.d/vps-node-ops-backup"
V2BX_CONF="/etc/V2bX/config.json"
V2BX_HY2_CONF="/etc/V2bX/hy2config.yaml"

# ==========================================================
# ANSI Color Palette (auto-disabled if non-TTY or NO_COLOR)
# ==========================================================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RST=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'
  C_BCYAN=$'\033[1;36m'
  C_BLUE=$'\033[34m'
  C_GREEN=$'\033[1;32m'
  C_YELLOW=$'\033[1;33m'
  C_RED=$'\033[1;31m'
  C_WHITE=$'\033[1;37m'
  C_MAG=$'\033[1;35m'
else
  C_RST=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_BCYAN=""
  C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_WHITE=""; C_MAG=""
fi

ok()   { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RST" "$*"; }
info() { printf '%s[INFO]%s %s\n' "$C_CYAN" "$C_RST" "$*"; }
warn() { printf '%s[警告]%s %s\n' "$C_YELLOW" "$C_RST" "$*"; }
err()  { printf '%s[錯誤]%s %s\n' "$C_RED" "$C_RST" "$*"; }
hdr()  { printf '\n%s── %s ──%s\n' "$C_BCYAN" "$*" "$C_RST"; }

# ==========================================================
# Helper Functions
# ==========================================================
append_sysctl() {
  local key="$1"
  local val="$2"
  local path="/proc/sys/${key//./\/}"
  if [ -e "$path" ]; then
    SYSCTL_CONTENT="${SYSCTL_CONTENT}
${key} = ${val}"
  fi
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    err "此操作需要 root 權限，請執行: sudo bash $0"
    return 1
  fi
  return 0
}

show_ops_urls() {
  PUB_IP=$(curl -sS --max-time 4 https://api.ipify.org 2>/dev/null || echo "<伺服器IP>")
  hdr "上線常用網址與收尾 Checklist"
  printf '  %s本機公網 IP%s     : %s%s%s\n' "$C_DIM" "$C_RST" "$C_WHITE" "$PUB_IP" "$C_RST"
  printf '  %s[ ] 1. Itdog 測延遲%s : %shttps://www.itdog.cn/ping/%s%s\n' "$C_CYAN" "$C_RST" "$C_WHITE" "$PUB_IP" "$C_RST"
  printf '  %s[ ] 2. Cloudflare%s  : %shttps://dash.cloudflare.com/%s\n' "$C_CYAN" "$C_RST" "$C_WHITE" "$C_RST"
  printf '  %s[ ] 3. Xboard 面板%s : 添加節點、填寫伺服器價格與單用戶限速\n' "$C_CYAN" "$C_RST"
  printf '  %s[ ] 4. hy2 檢查%s    : 確認節點帶寬未與面板限速對撞\n' "$C_CYAN" "$C_RST"
}

# ==========================================================
# Environment & V2bX Auto-Detection (Read-Only, Zero Secrets)
# ==========================================================
detect_env() {
  CPU_CORES=$(nproc 2>/dev/null || echo 1)
  RAM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 1048576)
  RAM_MB=$((RAM_KB / 1024))
  SWAP_MB=$(awk '/SwapTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
  KERNEL_VER=$(uname -r)

  AVAIL_CC=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "")
  CUR_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
  CUR_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
  HAS_BBR=0
  echo "$AVAIL_CC" | grep -qw "bbr" && HAS_BBR=1

  DEF_IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
  IFACE_MTU="1500"
  NIC_SPEED="virtual/unknown"
  if [ -n "$DEF_IFACE" ]; then
    [ -r "/sys/class/net/${DEF_IFACE}/mtu" ] && IFACE_MTU=$(cat "/sys/class/net/${DEF_IFACE}/mtu" 2>/dev/null || echo "1500")
    if [ -r "/sys/class/net/${DEF_IFACE}/speed" ]; then
      RAW_SPD=$(cat "/sys/class/net/${DEF_IFACE}/speed" 2>/dev/null || echo "-1")
      case "$RAW_SPD" in
        ''|*[!0-9]*) ;;
        *) [ "$RAW_SPD" -gt 0 ] && NIC_SPEED="${RAW_SPD} Mbps" ;;
      esac
    fi
  fi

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
}

# ==========================================================
# Scan & Archive Conflicting Sysctl Files
# ==========================================================
scan_sysctl_conflicts() {
  CONFLICT_FILES=""
  CONFLICT_CNT=0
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
      ok "已歸檔衝突配置: $f -> ${BAK_DIR}/"
    done
  fi
}

# ==========================================================
# Built-in BBR Script Favorites (#1, #5, #7, #20, #24)
# ==========================================================
run_dns_purify() {
  require_root || return 1
  hdr "DNS 淨化 / 抗污染 (對應 bbr #5)"
  printf '%s當前 /etc/resolv.conf:%s\n' "$C_DIM" "$C_RST"
  grep -E '^nameserver' /etc/resolv.conf 2>/dev/null || echo "  (空)"
  echo ""
  printf '  %s1)%s 鎖定國外純淨 DNS (1.1.1.1 + 8.8.8.8，防 DHCP 覆寫)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 鎖定國內 DNS (223.5.5.5 + 119.29.29.29，防 DHCP 覆寫)\n' "$C_WHITE" "$C_RST"
  printf '  %s3)%s 解鎖 /etc/resolv.conf 並還原備份\n' "$C_WHITE" "$C_RST"
  printf '  %s0)%s 返回\n' "$C_DIM" "$C_RST"
  read -r -p "${C_BCYAN}請選擇 [0-3]: ${C_RST}" dns_c
  case "$dns_c" in
    1|2)
      chattr -i /etc/resolv.conf 2>/dev/null || true
      [ -f /etc/resolv.conf ] && [ ! -f /etc/resolv.conf.vpsops.bak ] && cp -f /etc/resolv.conf /etc/resolv.conf.vpsops.bak
      rm -f /etc/resolv.conf
      if [ "$dns_c" = "1" ]; then
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf
      else
        printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\noptions timeout:2 attempts:2 rotate\n' > /etc/resolv.conf
      fi
      chattr +i /etc/resolv.conf 2>/dev/null || true
      ok "已更新並鎖定 /etc/resolv.conf。"
      ;;
    3)
      chattr -i /etc/resolv.conf 2>/dev/null || true
      if [ -f /etc/resolv.conf.vpsops.bak ]; then
        mv -f /etc/resolv.conf.vpsops.bak /etc/resolv.conf
        ok "已解鎖並還原 /etc/resolv.conf。"
      else
        ok "已解除 /etc/resolv.conf 鎖定。"
      fi
      ;;
    *) ;;
  esac
}

run_ipv4_priority() {
  require_root || return 1
  hdr "IPv4 / IPv6 優先級設置 (對應 bbr #7 / 原第一腳本)"
  printf '  %s1)%s 設置 IPv4 優先 (推薦：避免 Google 跳驗證碼與雙棧異常)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 恢復系統默認 (IPv6 優先)\n' "$C_WHITE" "$C_RST"
  printf '  %s0)%s 返回\n' "$C_DIM" "$C_RST"
  read -r -p "${C_BCYAN}請選擇 [0-2，默認 1]: ${C_RST}" ip_c
  ip_c="${ip_c:-1}"
  case "$ip_c" in
    1)
      touch /etc/gai.conf
      if grep -q '^precedence ::ffff:0:0/96  100' /etc/gai.conf 2>/dev/null; then
        ok "/etc/gai.conf 已是 IPv4 優先。"
      else
        sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
        echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
        ok "已設定 IPv4 優先 (/etc/gai.conf)。"
      fi
      ;;
    2)
      [ -f /etc/gai.conf ] && sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
      ok "已恢復系統默認優先級。"
      ;;
    *) ;;
  esac
}

run_speedtest() {
  hdr "伺服器帶寬測速 (對應 bbr #20)"
  printf '  %s1)%s 快速雙向測速 (Cloudflare 50MB 下載 + 10MB 上傳，免安裝)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 運行官方 Ookla speedtest (若已安裝)\n' "$C_WHITE" "$C_RST"
  printf '  %s0)%s 返回\n' "$C_DIM" "$C_RST"
  read -r -p "${C_BCYAN}請選擇 [0-2，默認 1]: ${C_RST}" st_c
  st_c="${st_c:-1}"
  case "$st_c" in
    1)
      command -v curl >/dev/null 2>&1 || { err "未安裝 curl。"; return 1; }
      info "測試下載速率 (50MB)..."
      DL_BPS=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 12 \
        "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null || echo "0")
      DL_MBPS=$(echo "$DL_BPS" | awk '{printf "%.1f", ($1 * 8) / 1000000}')
      info "測試上傳速率 (10MB)..."
      UL_BPS=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | curl -sS -o /dev/null -w '%{speed_upload}' \
        --max-time 12 --data-binary @- "https://speed.cloudflare.com/__up" 2>/dev/null || echo "0")
      UL_MBPS=$(echo "$UL_BPS" | awk '{printf "%.1f", ($1 * 8) / 1000000}')
      ok "Cloudflare 實測結果: 下載 ${C_WHITE}${DL_MBPS} Mbps${C_RST} | 上傳 ${C_WHITE}${UL_MBPS} Mbps${C_RST}"
      ;;
    2)
      if command -v speedtest >/dev/null 2>&1; then
        speedtest --accept-license --accept-gdpr
      else
        info "未偵測到官方 speedtest，可用以下命令安裝："
        echo "  curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | sudo bash && sudo apt install -y speedtest"
      fi
      ;;
    *) ;;
  esac
}

run_return_route() {
  hdr "中國三網回程路由測試 (對應 bbr #24: backtrace)"
  if command -v backtrace >/dev/null 2>&1; then
    backtrace
  else
    read -r -p "${C_YELLOW}將下載並執行 zhanghanyun/backtrace 測試三網回程，確認？[Y/n]: ${C_RST}" bt_c
    bt_c="${bt_c:-Y}"
    if [ "$bt_c" = "y" ] || [ "$bt_c" = "Y" ]; then
      curl -sSf https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh | sh
    fi
  fi
}

run_bbr_v3_installer() {
  require_root || return 1
  hdr "XanMod 內核 + BBR v3 安裝入口 (對應 bbr #1)"
  warn "僅 VLESS/TCP 協議需要 XanMod + BBR v3；純 hy2 節點無需更換內核。"
  read -r -p "${C_BCYAN}確認安裝 Eric86777/vps-tcp-tune 別名 (bbr)？[Y/n]: ${C_RST}" b_c
  b_c="${b_c:-Y}"
  if [ "$b_c" = "y" ] || [ "$b_c" = "Y" ]; then
    bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)")
    ok "已安裝 bbr 別名。執行 source ~/.bashrc 後輸入 bbr 選 1 安裝內核並重啟。"
  fi
}

# ==========================================================
# Bandwidth Detection Helper for Tuner
# ==========================================================
detect_bandwidth() {
  DETECTED_MBPS=0
  hdr "伺服器出口帶寬檢測"
  printf '%s網卡: %s | 鏈路速率: %s | MTU: %s%s\n' "$C_DIM" "${DEF_IFACE:-unknown}" "$NIC_SPEED" "$IFACE_MTU" "$C_RST"
  printf '  %s1)%s 自動快速測速 (Cloudflare 50MB，約 3-8 秒)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 手動輸入伺服器實際可用帶寬 (Mbps)\n' "$C_WHITE" "$C_RST"
  printf '  %s3)%s 跳過測速 (默認按 500 Mbps 參考)\n' "$C_WHITE" "$C_RST"
  read -r -p "${C_BCYAN}請選擇 [1-3，默認 1]: ${C_RST}" bw_choice
  bw_choice="${bw_choice:-1}"

  case "$bw_choice" in
    1)
      if command -v curl >/dev/null 2>&1; then
        info "正在測速..."
        SPD_BPS=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 8 \
          "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null || echo "0")
        SPD_INT=$(echo "$SPD_BPS" | awk '{printf "%d", ($1 * 8) / 1000000}')
        if [ "$SPD_INT" -gt 0 ]; then
          DETECTED_MBPS="$SPD_INT"
          ok "實測出口帶寬約: ${C_WHITE}${DETECTED_MBPS} Mbps${C_RST}"
        else
          warn "測速超時，改用默認 500 Mbps。"
          DETECTED_MBPS=500
        fi
      else
        DETECTED_MBPS=500
      fi
      ;;
    2)
      read -r -p "${C_BCYAN}請輸入伺服器帶寬 (Mbps，例如 2500 或住宅上傳 100): ${C_RST}" DETECTED_MBPS
      case "$DETECTED_MBPS" in ''|*[!0-9]*) DETECTED_MBPS=500 ;; esac
      [ "$DETECTED_MBPS" -lt 10 ] && DETECTED_MBPS=100
      ;;
    *) DETECTED_MBPS=500 ;;
  esac
}

# ==========================================================
# Module 1: Old VPS Deep Lag Diagnosis + Confirm-to-Fix
# ==========================================================
run_deep_diagnosis() {
  hdr "老機子深度卡頓診斷 (只讀掃描，未改動系統)"
  ISSUES=0; NEED_SYSCTL_FIX=0; NEED_CONFLICT_CLEAN=0; NEED_FD_FIX=0

  scan_sysctl_conflicts
  CUR_RMEM=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  CUR_WMEM=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
  CUR_NOTSENT=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || echo 4294967295)

  printf '\n%s[1/6]%s 檢查內核緩衝區與舊腳本衝突...\n' "$C_WHITE" "$C_RST"
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    printf '  %s[警告]%s 發現 %s 個第三方 sysctl 文件可能互相覆寫:%s\n' "$C_YELLOW" "$C_RST" "$CONFLICT_CNT" "$CONFLICT_FILES"
    ISSUES=$((ISSUES + 1)); NEED_CONFLICT_CLEAN=1; NEED_SYSCTL_FIX=1
  else
    printf '  %s[正常]%s 未發現多份互相衝突的 sysctl 規則。\n' "$C_GREEN" "$C_RST"
  fi
  if [ "$DET_HY2" -eq 1 ] && [ "$CUR_RMEM" -lt 4194304 ]; then
    printf '  %s[嚴重]%s hy2/UDP 運行中，但 rmem_max 僅 %s KB (< 4 MB)，易觸發 QUIC 丟包！\n' "$C_RED" "$C_RST" "$((CUR_RMEM / 1024))"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  elif [ "$RAM_MB" -le 4800 ] && [ "$CUR_RMEM" -gt 16777216 ]; then
    printf '  %s[警告]%s 4GB 以下機型 rmem_max=%s MB 偏大，高併發易引發 Bufferbloat 或內存壓力。\n' "$C_YELLOW" "$C_RST" "$((CUR_RMEM / 1048576))"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    printf '  %s[正常]%s rmem_max=%s KB / wmem_max=%s KB。\n' "$C_GREEN" "$C_RST" "$((CUR_RMEM / 1024))" "$((CUR_WMEM / 1024))"
  fi
  if [ "$CUR_NOTSENT" -gt 131072 ]; then
    printf '  %s[建議]%s tcp_notsent_lowat 未收斂 (%s)，收斂至 16384 可降低排隊延遲。\n' "$C_CYAN" "$C_RST" "$CUR_NOTSENT"
    NEED_SYSCTL_FIX=1
  fi

  printf '\n%s[2/6]%s 檢查 UDP 內核丟包 (hy2 關鍵指標)...\n' "$C_WHITE" "$C_RST"
  UDP_STATS=$(awk '/^Udp:/{if(n++) print $0}' /proc/net/snmp 2>/dev/null)
  if [ -n "$UDP_STATS" ]; then
    UDP_IN_ERR=$(echo "$UDP_STATS" | awk '{print $4}')
    UDP_RCV_ERR=$(echo "$UDP_STATS" | awk '{print $6}')
    UDP_SND_ERR=$(echo "$UDP_STATS" | awk '{print $7}')
    if [ "${UDP_RCV_ERR:-0}" -gt 100 ] || [ "${UDP_IN_ERR:-0}" -gt 500 ]; then
      printf '  %s[嚴重]%s 累計 UDP 內核錯誤: InErrors=%s, RcvbufErrors=%s, SndbufErrors=%s\n' "$C_RED" "$C_RST" "$UDP_IN_ERR" "$UDP_RCV_ERR" "$UDP_SND_ERR"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
    else
      printf '  %s[正常]%s UDP 內核丟包極低 (InErrors=%s, RcvbufErrors=%s)。\n' "$C_GREEN" "$C_RST" "${UDP_IN_ERR:-0}" "${UDP_RCV_ERR:-0}"
    fi
  fi

  printf '\n%s[3/6]%s 檢查 CPU 搶佔 (Steal Time) 與 OOM 歷史...\n' "$C_WHITE" "$C_RST"
  if command -v vmstat >/dev/null 2>&1; then
    CPU_LINE=$(vmstat 1 2 | tail -n 1)
    C_US=$(echo "$CPU_LINE" | awk '{print $13}')
    C_SY=$(echo "$CPU_LINE" | awk '{print $14}')
    C_ID=$(echo "$CPU_LINE" | awk '{print $15}')
    C_ST=$(echo "$CPU_LINE" | awk '{print $17}')
    if [ "${C_ST:-0}" -ge 5 ]; then
      printf '  %s[嚴重]%s 母雞 CPU 搶佔偏高: st=%s%% (us=%s%% sy=%s%% id=%s%%) → 宿主超售。\n' "$C_RED" "$C_RST" "$C_ST" "$C_US" "$C_SY" "$C_ID"
      ISSUES=$((ISSUES + 1))
    elif [ "${C_ID:-100}" -le 15 ]; then
      printf '  %s[嚴重]%s CPU 幾乎打滿: us=%s%% sy=%s%% id=%s%%。\n' "$C_RED" "$C_RST" "$C_US" "$C_SY" "$C_ID"
      ISSUES=$((ISSUES + 1))
    else
      printf '  %s[正常]%s CPU 寬裕 (us=%s%% sy=%s%% id=%s%% st=%s%%)。\n' "$C_GREEN" "$C_RST" "$C_US" "$C_SY" "$C_ID" "$C_ST"
    fi
  fi
  OOM_CNT=$(dmesg 2>/dev/null | grep -ci 'out of memory\|killed process' || true)
  if [ "${OOM_CNT:-0}" -gt 0 ]; then
    printf '  %s[嚴重]%s 發現 %s 次 OOM 殺進程記錄！建議縮小單連接緩衝並添加 Swap。\n' "$C_RED" "$C_RST" "$OOM_CNT"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    printf '  %s[正常]%s 無 OOM 殺進程記錄 (RAM=%sMB, Swap=%sMB)。\n' "$C_GREEN" "$C_RST" "$RAM_MB" "$SWAP_MB"
  fi

  printf '\n%s[4/6]%s 檢查 5 秒實時 TCP 重傳率與 Conntrack...\n' "$C_WHITE" "$C_RST"
  if command -v nstat >/dev/null 2>&1; then
    nstat -z TcpRetransSegs TcpOutSegs >/dev/null 2>&1 || true
    sleep 5
    R_OUT=$(nstat -z TcpRetransSegs TcpOutSegs 2>/dev/null)
    R_SEG=$(echo "$R_OUT" | awk '/TcpRetransSegs/{print $2}')
    O_SEG=$(echo "$R_OUT" | awk '/TcpOutSegs/{print $2}')
    if [ "${O_SEG:-0}" -gt 50 ]; then
      R_PCT=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{printf "%.2f", (r*100.0)/o}')
      R_HIGH=$(awk -v r="${R_SEG:-0}" -v o="$O_SEG" 'BEGIN{print ((r*100.0)/o >= 3.0) ? 1 : 0}')
      if [ "$R_HIGH" -eq 1 ]; then
        printf '  %s[嚴重]%s TCP 重傳率高達 %s%% (%s/%s) → 外部線路丟包或 ISP 限速！\n' "$C_RED" "$C_RST" "$R_PCT" "$R_SEG" "$O_SEG"
        ISSUES=$((ISSUES + 1))
      else
        printf '  %s[正常]%s TCP 重傳率 %s%% (%s/%s)。\n' "$C_GREEN" "$C_RST" "$R_PCT" "$R_SEG" "$O_SEG"
      fi
    else
      printf '  %s[資訊]%s 5 秒內活躍 TCP 封包少 (%s)，略過重傳率判定。\n' "$C_DIM" "$C_RST" "${O_SEG:-0}"
    fi
  fi
  if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
    CT_C=$(cat /proc/sys/net/netfilter/nf_conntrack_count)
    CT_M=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
    CT_PCT=$((CT_C * 100 / (CT_M + 1)))
    if [ "$CT_PCT" -ge 75 ]; then
      printf '  %s[嚴重]%s Conntrack 佔用達 %s%% (%s/%s)！\n' "$C_RED" "$C_RST" "$CT_PCT" "$CT_C" "$CT_M"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
    else
      printf '  %s[正常]%s Conntrack 佔用 %s%% (%s/%s)。\n' "$C_GREEN" "$C_RST" "$CT_PCT" "$CT_C" "$CT_M"
    fi
  fi

  printf '\n%s[5/6]%s 檢查 V2bX 進程、文件描述符上限與 hy2 限速衝突...\n' "$C_WHITE" "$C_RST"
  if [ "$DET_V2BX" -eq 1 ]; then
    V2_PID=$(pgrep -x V2bX 2>/dev/null | head -n 1 || true)
    if [ -n "$V2_PID" ] && [ -r "/proc/${V2_PID}/limits" ]; then
      FD_SOFT=$(awk '/Max open files/{print $4}' "/proc/${V2_PID}/limits" 2>/dev/null || echo 0)
      if [ "${FD_SOFT:-0}" -lt 65535 ]; then
        printf '  %s[嚴重]%s V2bX LimitNOFILE 僅 %s (< 65535)，高併發會卡頓或斷連！\n' "$C_RED" "$C_RST" "$FD_SOFT"
        ISSUES=$((ISSUES + 1)); NEED_FD_FIX=1
      else
        printf '  %s[正常]%s V2bX 文件描述符上限充足 (%s)。\n' "$C_GREEN" "$C_RST" "$FD_SOFT"
      fi
    fi
    printf '  %s[資訊]%s V2bX Cores=%s | 監聽 UDP=%s / TCP=%s\n' "$C_CYAN" "$C_RST" "${V2BX_CORES:-unknown}" "$V2BX_UDP_CNT" "$V2BX_TCP_CNT"
    if [ -r "$V2BX_HY2_CONF" ]; then
      printf '  %s[資訊]%s %s 帶寬設定：\n' "$C_CYAN" "$C_RST" "$V2BX_HY2_CONF"
      grep -Ei 'ignoreClientBandwidth|up:|down:|bandwidth' "$V2BX_HY2_CONF" 2>/dev/null | sed 's/^/         /' | head -n 6 || true
    fi
  else
    printf '  %s[資訊]%s 未偵測到運行中的 V2bX 進程。\n' "$C_DIM" "$C_RST"
  fi

  printf '\n%s[6/6]%s 檢查網卡 MTU 與住宅寬頻適配...\n' "$C_WHITE" "$C_RST"
  MTU_PROBE=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 0)
  if [ "$IFACE_MTU" -lt 1500 ] && [ "$MTU_PROBE" -eq 0 ]; then
    printf '  %s[警告]%s 網卡 MTU=%s (住宅 PPPoE 常見) 但未開 tcp_mtu_probing！\n' "$C_YELLOW" "$C_RST" "$IFACE_MTU"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    printf '  %s[正常]%s 網卡 MTU=%s, tcp_mtu_probing=%s。\n' "$C_GREEN" "$C_RST" "$IFACE_MTU" "$MTU_PROBE"
  fi

  hdr "診斷結論"
  if [ "$ISSUES" -eq 0 ]; then
    ok "本機硬體、緩衝區、UDP 丟包與 V2bX 均無異常。"
    echo "  若大陸 hy2 仍卡，請用主選單 7 測三網回程，並排查大陸 UDP QoS 與面板限速對撞。"
  else
    warn "共發現 ${ISSUES} 項可優化或需關注的問題。"
  fi

  if [ "$NEED_SYSCTL_FIX" -eq 1 ] || [ "$NEED_FD_FIX" -eq 1 ] || [ "$NEED_CONFLICT_CLEAN" -eq 1 ]; then
    echo ""
    printf '%s建議修復項目：%s\n' "$C_WHITE" "$C_RST"
    [ "$NEED_CONFLICT_CLEAN" -eq 1 ] && echo "  - 歸檔清理衝突的第三方 sysctl 文件"
    [ "$NEED_FD_FIX" -eq 1 ] && echo "  - 提高 V2bX systemd LimitNOFILE 至 1048576"
    [ "$NEED_SYSCTL_FIX" -eq 1 ] && echo "  - 套用自適應單一乾淨 sysctl 配置"
    echo ""
    read -r -p "${C_BCYAN}是否確認執行上述修復？[Y/n]: ${C_RST}" DO_FIX
    DO_FIX="${DO_FIX:-Y}"
    case "$DO_FIX" in
      y|Y)
        require_root || return 1
        [ "$NEED_CONFLICT_CLEAN" -eq 1 ] && archive_conflicting_sysctls
        if [ "$NEED_FD_FIX" -eq 1 ] && [ -d /etc/systemd/system ]; then
          mkdir -p /etc/systemd/system/V2bX.service.d
          printf '[Service]\nLimitNOFILE=1048576\n' > /etc/systemd/system/V2bX.service.d/limits.conf
          systemctl daemon-reload 2>/dev/null || true
          ok "已更新 V2bX LimitNOFILE=1048576 (重啟生效: systemctl restart V2bX)。"
        fi
        [ "$NEED_SYSCTL_FIX" -eq 1 ] && run_tuning
        ;;
      *) info "已略過修復。" ;;
    esac
  fi
}

# ==========================================================
# Module 2: Adaptive Network Tuning & Mode Switcher (bbr #3)
# ==========================================================
run_tuning() {
  require_root || return 1
  hdr "步驟 1/4: 選擇節點角色"
  printf '  %s1)%s 數據中心直連 / 落地機 (如 ISIF / 一般 VPS)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 中轉機 / 入口機 (Realm/GOST/轉發：開 ip_forward + 擴容 conntrack)\n' "$C_WHITE" "$C_RST"
  printf '  %s3)%s ISP 家庭/住宅寬頻節點 (防突發保守緩衝 + MTU 探測)\n' "$C_WHITE" "$C_RST"
  DEF_ROLE=1; [ "$DET_RELAY" -eq 1 ] && DEF_ROLE=2
  read -r -p "${C_BCYAN}請選擇 [1-3，默認 ${DEF_ROLE}]: ${C_RST}" ROLE_CHOICE
  ROLE_CHOICE="${ROLE_CHOICE:-$DEF_ROLE}"
  case "$ROLE_CHOICE" in 1|2|3) ;; *) ROLE_CHOICE=1 ;; esac

  hdr "步驟 2/4: 選擇協議模式 (隨時可重跑切換)"
  printf '  %s1)%s 純 Hysteria2 / TUIC (UDP/QUIC)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 純 VLESS / Trojan / SS / Snell (TCP)\n' "$C_WHITE" "$C_RST"
  printf '  %s3)%s 雙協議兼容模式 (hy2 + VLESS 混跑或隨時切換，推薦)\n' "$C_WHITE" "$C_RST"
  DEF_PROTO=3
  [ "$DET_HY2" -eq 1 ] && [ "$DET_TCP" -eq 0 ] && DEF_PROTO=1
  [ "$DET_HY2" -eq 0 ] && [ "$DET_TCP" -eq 1 ] && DEF_PROTO=2
  read -r -p "${C_BCYAN}請選擇 [1-3，默認 ${DEF_PROTO}]: ${C_RST}" PROTO_CHOICE
  PROTO_CHOICE="${PROTO_CHOICE:-$DEF_PROTO}"
  case "$PROTO_CHOICE" in 1|2|3) ;; *) PROTO_CHOICE=3 ;; esac

  detect_bandwidth

  hdr "步驟 3/4: Xboard 面板單用戶限速 (不限速整機口徑)"
  read -r -p "${C_BCYAN}請輸入單用戶限速 Mbps (不限速填 0) [默認 20]: ${C_RST}" USER_LIMIT
  USER_LIMIT="${USER_LIMIT:-20}"
  case "$USER_LIMIT" in ''|*[!0-9]*) USER_LIMIT=20 ;; esac

  hdr "步驟 4/4: 目標線路延遲 (RTT)"
  printf '  %s1)%s 亞太線路 (台/港/日/新/韓，RTT ~60 ms)\n' "$C_WHITE" "$C_RST"
  printf '  %s2)%s 歐美跨洋 (美西/美東/歐洲，RTT ~180 ms)\n' "$C_WHITE" "$C_RST"
  printf '  %s3)%s 自定義 RTT (ms)\n' "$C_WHITE" "$C_RST"
  read -r -p "${C_BCYAN}請選擇 [1-3，默認 1]: ${C_RST}" RTT_CHOICE
  RTT_CHOICE="${RTT_CHOICE:-1}"
  case "$RTT_CHOICE" in
    2) RTT_MS=180 ;;
    3)
      read -r -p "${C_BCYAN}請輸入平均 RTT (ms): ${C_RST}" RTT_MS
      case "$RTT_MS" in ''|*[!0-9]*) RTT_MS=60 ;; esac
      [ "$RTT_MS" -lt 10 ] && RTT_MS=60
      ;;
    *) RTT_MS=60 ;;
  esac

  if [ "$USER_LIMIT" -gt 0 ]; then
    CALC_MBPS="$USER_LIMIT"
  else
    CALC_MBPS="$DETECTED_MBPS"
    [ "$CALC_MBPS" -gt 500 ] && CALC_MBPS=500
  fi
  [ "$ROLE_CHOICE" -eq 2 ] && [ "$CALC_MBPS" -lt 200 ] && CALC_MBPS=200

  if [ "$RAM_MB" -le 1200 ]; then RAM_CAP=4194304
  elif [ "$RAM_MB" -le 2400 ]; then RAM_CAP=6291456
  elif [ "$RAM_MB" -le 4800 ]; then RAM_CAP=8388608
  elif [ "$RAM_MB" -le 9600 ]; then RAM_CAP=16777216
  else RAM_CAP=33554432
  fi
  [ "$ROLE_CHOICE" -eq 3 ] && [ "$RAM_CAP" -gt 8388608 ] && RAM_CAP=8388608

  BDP_BYTES=$((CALC_MBPS * 125 * RTT_MS))
  TCP_MAX=$((BDP_BYTES * 4))
  [ "$TCP_MAX" -lt 2097152 ] && TCP_MAX=2097152
  [ "$TCP_MAX" -gt "$RAM_CAP" ] && TCP_MAX="$RAM_CAP"

  CORE_MAX="$TCP_MAX"
  if [ "$PROTO_CHOICE" -eq 1 ] || [ "$PROTO_CHOICE" -eq 3 ]; then
    UDP_FLOOR=4194304
    [ "$RAM_MB" -ge 3500 ] && [ "$ROLE_CHOICE" -ne 3 ] && UDP_FLOOR=8388608
    [ "$CORE_MAX" -lt "$UDP_FLOOR" ] && CORE_MAX="$UDP_FLOOR"
    [ "$CORE_MAX" -gt "$RAM_CAP" ] && CORE_MAX="$RAM_CAP"
  fi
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

  ROLE_LABEL="Landing/DC"
  [ "$ROLE_CHOICE" -eq 2 ] && ROLE_LABEL="Relay/Transit"
  [ "$ROLE_CHOICE" -eq 3 ] && ROLE_LABEL="Residential-ISP"
  PROTO_LABEL="Dual (hy2 + VLESS/TCP)"
  [ "$PROTO_CHOICE" -eq 1 ] && PROTO_LABEL="Pure hy2/UDP"
  [ "$PROTO_CHOICE" -eq 2 ] && PROTO_LABEL="Pure VLESS/TCP"

  SYSCTL_CONTENT="# Generated by vps-node-ops.sh (v3.2)
# Role: ${ROLE_LABEL} | Proto: ${PROTO_LABEL} | V2bX: ${DET_V2BX}
# HW: ${CPU_CORES}C/${RAM_MB}MB | BW: ${DETECTED_MBPS}M | Limit: ${USER_LIMIT}M | RTT: ${RTT_MS}ms"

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

  hdr "即將套用的方案摘要"
  printf '  角色 / 協議  : %s%s | %s%s\n' "$C_WHITE" "$ROLE_LABEL" "$PROTO_LABEL" "$C_RST"
  printf '  UDP/Core上限 : %s%s MB%s | TCP單線上限: %s%s MB%s\n' "$C_GREEN" "$((CORE_MAX / 1048576))" "$C_RST" "$C_GREEN" "$((TCP_MAX / 1048576))" "$C_RST"
  printf '  隊列深度     : backlog=%s, somaxconn=%s\n' "$BACKLOG" "$SOMAXCONN"
  echo ""
  read -r -p "${C_BCYAN}確認寫入並套用至 ${CONF_FILE}？[Y/n]: ${C_RST}" CONFIRM
  CONFIRM="${CONFIRM:-Y}"
  case "$CONFIRM" in y|Y) ;; *) info "已取消。"; return 0 ;; esac

  scan_sysctl_conflicts
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    warn "發現其他 sysctl 文件可能覆寫緩衝區:${CONFLICT_FILES}"
    read -r -p "${C_YELLOW}是否備份移走衝突文件？[Y/n]: ${C_RST}" CLEAN_C
    CLEAN_C="${CLEAN_C:-Y}"
    case "$CLEAN_C" in y|Y) archive_conflicting_sysctls ;; esac
  fi

  mkdir -p /etc/sysctl.d "$BAK_DIR"
  TMP_FILE=$(mktemp)
  printf '%s\n' "$SYSCTL_CONTENT" > "$TMP_FILE"
  if [ -f "$CONF_FILE" ] && cmp -s "$TMP_FILE" "$CONF_FILE"; then
    ok "${CONF_FILE} 已是最新。"
    rm -f "$TMP_FILE"
  else
    [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "${BAK_DIR}/99-vps-node-ops.conf.$(date +%Y%m%d%H%M%S)"
    mv -f "$TMP_FILE" "$CONF_FILE"
    chmod 644 "$CONF_FILE"
    ok "已寫入 ${CONF_FILE}"
  fi
  sysctl -p "$CONF_FILE" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
  ok "sysctl 已即時生效。"
}

# ==========================================================
# Module 3: New Monthly VPS One-Stop SOP
# ==========================================================
run_new_vps_sop() {
  require_root || return 1
  hdr "新機開局一鍵整合 SOP (取代多腳本疊加)"

  read -r -p "${C_BCYAN}1) 安裝基礎依賴 (sudo curl wget ca-certificates iproute2 procps)? [Y/n]: ${C_RST}" S1
  S1="${S1:-Y}"
  if [ "$S1" = "y" ] || [ "$S1" = "Y" ]; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y sudo curl wget ca-certificates iproute2 procps
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y sudo curl wget ca-certificates iproute procps-ng
    fi
  fi

  read -r -p "${C_BCYAN}2) 設置 IPv4 優先 (/etc/gai.conf)? [Y/n]: ${C_RST}" S_IP
  S_IP="${S_IP:-Y}"
  [ "$S_IP" = "y" ] || [ "$S_IP" = "Y" ] && run_ipv4_priority

  read -r -p "${C_BCYAN}3) 執行 DNS 淨化 (鎖定 1.1.1.1 + 8.8.8.8)? [Y/n]: ${C_RST}" S_DNS
  S_DNS="${S_DNS:-Y}"
  [ "$S_DNS" = "y" ] || [ "$S_DNS" = "Y" ] && run_dns_purify

  read -r -p "${C_BCYAN}4) 安裝 XanMod + BBR v3 別名 (VLESS 用，純 hy2 可選 N)? [y/N]: ${C_RST}" S2
  S2="${S2:-N}"
  [ "$S2" = "y" ] || [ "$S2" = "Y" ] && run_bbr_v3_installer

  read -r -p "${C_BCYAN}5) 立即安裝 V2bX 節點端? [Y/n]: ${C_RST}" S3
  S3="${S3:-Y}"
  if [ "$S3" = "y" ] || [ "$S3" = "Y" ]; then
    wget -N "https://raw.githubusercontent.com/Sakawat-hossain/V2bX/main/V2bX-script-master/install.sh" && bash install.sh
  fi

  read -r -p "${C_BCYAN}6) 立即執行自適應網絡調優 (推薦雙協議模式)? [Y/n]: ${C_RST}" S4
  S4="${S4:-Y}"
  if [ "$S4" = "y" ] || [ "$S4" = "Y" ]; then
    detect_env
    run_tuning
  fi

  read -r -p "${C_BCYAN}7) 立即跑一次三網回程路由測試 (backtrace)? [y/N]: ${C_RST}" S5
  S5="${S5:-N}"
  [ "$S5" = "y" ] || [ "$S5" = "Y" ] && run_return_route

  show_ops_urls
}

rollback_tune() {
  require_root || return 1
  if [ -f "$CONF_FILE" ]; then
    rm -f "$CONF_FILE"
    ok "已移除 ${CONF_FILE}"
  else
    info "未發現 ${CONF_FILE}。"
  fi
  sysctl --system >/dev/null 2>&1 || true
  ok "已重新載入系統 sysctl。"
}

# ==========================================================
# Main Menu (Clean Grouped Layout)
# ==========================================================
detect_env
echo ""
printf '%s╔══════════════════════════════════════════════════╗%s\n' "$C_BCYAN" "$C_RST"
printf '%s║%s  %sVPS 節點運維與卡頓診斷工具%s  %sv3.2%s                %s║%s\n' \
  "$C_BCYAN" "$C_RST" "$C_WHITE" "$C_RST" "$C_MAG" "$C_RST" "$C_BCYAN" "$C_RST"
printf '%s╚══════════════════════════════════════════════════╝%s\n' "$C_BCYAN" "$C_RST"

# Status block
CC_CLR="$C_YELLOW"; [ "$CUR_CC" = "bbr" ] && CC_CLR="$C_GREEN"
V2_STR="${C_DIM}未偵測${C_RST}"
[ "$DET_V2BX" -eq 1 ] && V2_STR="${C_GREEN}運行中${C_RST} (${V2BX_CORES:-unknown})"
HY_STR="${C_DIM}否${C_RST}"; [ "$DET_HY2" -eq 1 ] && HY_STR="${C_GREEN}是${C_RST}"
TCP_STR="${C_DIM}否${C_RST}"; [ "$DET_TCP" -eq 1 ] && TCP_STR="${C_GREEN}是${C_RST}"
RLY_STR="${C_DIM}否${C_RST}"; [ "$DET_RELAY" -eq 1 ] && RLY_STR="${C_YELLOW}是${C_RST}"

printf '  %s硬體%s : %s vCPU  |  %s MB RAM  |  Swap %s MB  |  MTU %s\n' \
  "$C_DIM" "$C_RST" "$CPU_CORES" "$RAM_MB" "$SWAP_MB" "$IFACE_MTU"
printf '  %s內核%s : %s  (%sCC=%s%s, Qdisc=%s)\n' \
  "$C_DIM" "$C_RST" "$KERNEL_VER" "$CC_CLR" "$CUR_CC" "$C_RST" "$CUR_QDISC"
printf '  %s偵測%s : V2bX %s  |  hy2 %s  |  TCP %s  |  中轉 %s\n' \
  "$C_DIM" "$C_RST" "$V2_STR" "$HY_STR" "$TCP_STR" "$RLY_STR"

printf '\n%s[核心診斷與開局]%s\n' "$C_BCYAN" "$C_RST"
printf '  %s1)%s 老機子深度卡頓診斷 + 確認後修復  %s★ 推薦%s\n' "$C_WHITE" "$C_RST" "$C_YELLOW" "$C_RST"
printf '  %s2)%s 自適應網絡調優 / 切換  %s(落地/中轉/住宅ISP × hy2/VLESS/雙協議)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"
printf '  %s3)%s 新機開局一鍵 SOP       %s(依賴→IPv4→DNS→BBRv3→V2bX→調優→網址)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"

printf '\n%s[原 bbr 常用項]%s\n' "$C_BCYAN" "$C_RST"
printf '  %s4)%s DNS 淨化 / 抗污染            %s(bbr #5)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"
printf '  %s5)%s IPv4 / IPv6 優先級設置       %s(bbr #7)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"
printf '  %s6)%s 伺服器帶寬測速               %s(bbr #20)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"
printf '  %s7)%s 中國三網回程路由測試         %s(bbr #24: backtrace)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"
printf '  %s8)%s 安裝 XanMod + BBR v3 別名    %s(bbr #1)%s\n' "$C_WHITE" "$C_RST" "$C_DIM" "$C_RST"

printf '\n%s[工具與還原]%s\n' "$C_BCYAN" "$C_RST"
printf '  %s9)%s 顯示上線常用網址 (Itdog / Cloudflare) 與還原選項\n' "$C_WHITE" "$C_RST"
printf '  %s0)%s 退出\n' "$C_DIM" "$C_RST"
echo ""

read -r -p "${C_BCYAN}請選擇 [0-9]: ${C_RST}" MAIN_CHOICE

case "$MAIN_CHOICE" in
  1) run_deep_diagnosis ;;
  2) run_tuning ;;
  3) run_new_vps_sop ;;
  4) run_dns_purify ;;
  5) run_ipv4_priority ;;
  6) run_speedtest ;;
  7) run_return_route ;;
  8) run_bbr_v3_installer ;;
  9)
    show_ops_urls
    echo ""
    read -r -p "${C_YELLOW}需要移除本腳本 sysctl 配置並還原嗎？[y/N]: ${C_RST}" RB
    [ "$RB" = "y" ] || [ "$RB" = "Y" ] && rollback_tune
    ;;
  0) exit 0 ;;
  *) warn "無效選項，已退出。" ;;
esac
