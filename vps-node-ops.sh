#!/usr/bin/env bash
# vps-node-ops.sh (v3.1)
# All-in-one VPS Provisioning, V2bX/Xboard Lag Diagnostics, and Network Ops Tool.
# Integrates:
#   - Old VPS deep lag diagnosis (UDP drops, sysctl conflicts, CPU steal, OOM, V2bX FD, MTU)
#   - Adaptive tuner (Landing / Relay / Residential ISP; hy2 / VLESS / Dual-mode)
#   - New VPS monthly SOP (deps -> BBR v3 -> DNS -> IPv4 priority -> V2bX -> tune -> URLs)
#   - Built-in DNS purification (bbr #5), IPv4 priority (bbr #7),
#     Bandwidth speedtest (bbr #20), China 3-ISP return route test (bbr #24),
#     and XanMod/BBR v3 installer (bbr #1).
#
# Run after uploading to your GitHub:
#   bash <(curl -fsSL "https://raw.githubusercontent.com/<USER>/<REPO>/main/vps-node-ops.sh")

CONF_FILE="/etc/sysctl.d/99-vps-node-ops.conf"
BAK_DIR="/etc/sysctl.d/vps-node-ops-backup"
V2BX_CONF="/etc/V2bX/config.json"
V2BX_HY2_CONF="/etc/V2bX/hy2config.yaml"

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
    echo "[ERROR] 此操作需要 root 權限，請執行: sudo bash $0"
    return 1
  fi
  return 0
}

show_ops_urls() {
  PUB_IP=$(curl -sS --max-time 4 https://api.ipify.org 2>/dev/null || echo "<伺服器IP>")
  echo ""
  echo "=== 上線常用網址與收尾 Checklist ==="
  echo "  本機公網 IP     : ${PUB_IP}"
  echo "  [ ] 1. Itdog 測延遲 : https://www.itdog.cn/ping/${PUB_IP}"
  echo "  [ ] 2. Cloudflare  : https://dash.cloudflare.com/"
  echo "  [ ] 3. Xboard 面板 : 添加節點、填寫伺服器價格與單用戶限速"
  echo "  [ ] 4. hy2 檢查    : 確認節點帶寬未與面板限速對撞"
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
      echo "[OK] 已歸檔衝突配置: $f -> ${BAK_DIR}/"
    done
  fi
}

# ==========================================================
# Built-in BBR Script Favorites (#1, #5, #7, #20, #24)
# ==========================================================
run_dns_purify() {
  require_root || return 1
  echo ""
  echo "=== DNS 淨化 / 抗污染 (對應 bbr #5) ==="
  echo "當前 /etc/resolv.conf:"
  grep -E '^nameserver' /etc/resolv.conf 2>/dev/null || echo "  (空)"
  echo ""
  echo "1) 鎖定國外純淨 DNS (Cloudflare 1.1.1.1 + Google 8.8.8.8，防 DHCP 覆寫)"
  echo "2) 鎖定國內 DNS (阿里雲 223.5.5.5 + 騰訊 119.29.29.29，防 DHCP 覆寫)"
  echo "3) 解鎖 /etc/resolv.conf 並還原備份"
  echo "0) 返回"
  read -r -p "請選擇 [0-3]: " dns_c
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
      echo "[OK] 已更新並鎖定 /etc/resolv.conf。"
      ;;
    3)
      chattr -i /etc/resolv.conf 2>/dev/null || true
      if [ -f /etc/resolv.conf.vpsops.bak ]; then
        mv -f /etc/resolv.conf.vpsops.bak /etc/resolv.conf
        echo "[OK] 已解鎖並還原 /etc/resolv.conf。"
      else
        echo "[OK] 已解除 /etc/resolv.conf 鎖定。"
      fi
      ;;
    *) ;;
  esac
}

run_ipv4_priority() {
  require_root || return 1
  echo ""
  echo "=== IPv4 / IPv6 優先級設置 (對應 bbr #7 / 原第一腳本) ==="
  echo "1) 設置 IPv4 優先 (推薦：避免 Google 跳驗證碼與雙棧異常)"
  echo "2) 恢復系統默認 (IPv6 優先)"
  echo "0) 返回"
  read -r -p "請選擇 [0-2，默認 1]: " ip_c
  ip_c="${ip_c:-1}"
  case "$ip_c" in
    1)
      touch /etc/gai.conf
      if grep -q '^precedence ::ffff:0:0/96  100' /etc/gai.conf 2>/dev/null; then
        echo "[OK] /etc/gai.conf 已是 IPv4 優先。"
      else
        sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
        echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
        echo "[OK] 已設定 IPv4 優先 (/etc/gai.conf)。"
      fi
      ;;
    2)
      [ -f /etc/gai.conf ] && sed -i '/precedence ::ffff:0:0\/96/d' /etc/gai.conf
      echo "[OK] 已恢復系統默認優先級。"
      ;;
    *) ;;
  esac
}

run_speedtest() {
  echo ""
  echo "=== 伺服器帶寬測速 (對應 bbr #20) ==="
  echo "1) 快速雙向測速 (Cloudflare 50MB 下載 + 10MB 上傳，免安裝)"
  echo "2) 運行官方 Ookla speedtest (若已安裝則直接跑)"
  echo "0) 返回"
  read -r -p "請選擇 [0-2，默認 1]: " st_c
  st_c="${st_c:-1}"
  case "$st_c" in
    1)
      if ! command -v curl >/dev/null 2>&1; then
        echo "[ERROR] 未安裝 curl。"
        return 1
      fi
      echo "[INFO] 測試下載速率 (50MB)..."
      DL_BPS=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 12 \
        "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null || echo "0")
      DL_MBPS=$(echo "$DL_BPS" | awk '{printf "%.1f", ($1 * 8) / 1000000}')
      echo "[INFO] 測試上傳速率 (10MB)..."
      UL_BPS=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | curl -sS -o /dev/null -w '%{speed_upload}' \
        --max-time 12 --data-binary @- "https://speed.cloudflare.com/__up" 2>/dev/null || echo "0")
      UL_MBPS=$(echo "$UL_BPS" | awk '{printf "%.1f", ($1 * 8) / 1000000}')
      echo "[OK] Cloudflare 實測結果: 下載 ${DL_MBPS} Mbps | 上傳 ${UL_MBPS} Mbps"
      ;;
    2)
      if command -v speedtest >/dev/null 2>&1; then
        speedtest --accept-license --accept-gdpr
      else
        echo "[INFO] 未偵測到官方 speedtest，改為提示安裝命令："
        echo "  curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | sudo bash && sudo apt install -y speedtest"
      fi
      ;;
    *) ;;
  esac
}

run_return_route() {
  echo ""
  echo "=== 中國三網回程路由測試 (對應 bbr #24: backtrace) ==="
  if command -v backtrace >/dev/null 2>&1; then
    backtrace
  else
    read -r -p "將下載並執行 zhanghanyun/backtrace 測試三網回程，確認？[Y/n]: " bt_c
    bt_c="${bt_c:-Y}"
    if [ "$bt_c" = "y" ] || [ "$bt_c" = "Y" ]; then
      curl -sSf https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh | sh
    fi
  fi
}

run_bbr_v3_installer() {
  require_root || return 1
  echo ""
  echo "=== XanMod 內核 + BBR v3 安裝入口 (對應 bbr #1) ==="
  echo "[提示] 僅 VLESS/TCP 協議需要 XanMod + BBR v3；純 hy2 節點無需更換內核。"
  read -r -p "確認安裝 Eric86777/vps-tcp-tune 別名 (bbr)？[Y/n]: " b_c
  b_c="${b_c:-Y}"
  if [ "$b_c" = "y" ] || [ "$b_c" = "Y" ]; then
    bash <(curl -fsSL "https://raw.githubusercontent.com/Eric86777/vps-tcp-tune/main/install-alias.sh?$(date +%s)")
    echo "[OK] 已安裝 bbr 別名。執行 source ~/.bashrc 後輸入 bbr 選 1 安裝內核並重啟。"
  fi
}

# ==========================================================
# Bandwidth Detection Helper for Tuner
# ==========================================================
detect_bandwidth() {
  DETECTED_MBPS=0
  echo ""
  echo "=== 伺服器出口帶寬檢測 ==="
  echo "網卡: ${DEF_IFACE:-unknown} | 鏈路速率: ${NIC_SPEED} | MTU: ${IFACE_MTU}"
  echo "1) 自動快速測速 (Cloudflare 50MB，約 3-8 秒)"
  echo "2) 手動輸入伺服器實際可用帶寬 (Mbps)"
  echo "3) 跳過測速 (默認按 500 Mbps 參考)"
  read -r -p "請選擇 [1-3，默認 1]: " bw_choice
  bw_choice="${bw_choice:-1}"

  case "$bw_choice" in
    1)
      if command -v curl >/dev/null 2>&1; then
        echo "[INFO] 正在測速..."
        SPD_BPS=$(curl -sS -o /dev/null -w '%{speed_download}' --max-time 8 \
          "https://speed.cloudflare.com/__down?bytes=50000000" 2>/dev/null || echo "0")
        SPD_INT=$(echo "$SPD_BPS" | awk '{printf "%d", ($1 * 8) / 1000000}')
        if [ "$SPD_INT" -gt 0 ]; then
          DETECTED_MBPS="$SPD_INT"
          echo "[OK] 實測出口帶寬約: ${DETECTED_MBPS} Mbps"
        else
          echo "[WARN] 測速超時，改用默認 500 Mbps。"
          DETECTED_MBPS=500
        fi
      else
        DETECTED_MBPS=500
      fi
      ;;
    2)
      read -r -p "請輸入伺服器帶寬 (Mbps，例如 2500 或住宅上傳 100): " DETECTED_MBPS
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
  echo ""
  echo "=========================================="
  echo "  老機子深度卡頓診斷 (只讀掃描，未改動系統)"
  echo "=========================================="

  ISSUES=0; NEED_SYSCTL_FIX=0; NEED_CONFLICT_CLEAN=0; NEED_FD_FIX=0

  scan_sysctl_conflicts
  CUR_RMEM=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  CUR_WMEM=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
  CUR_NOTSENT=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || echo 4294967295)

  echo "[1/6] 檢查內核緩衝區與舊腳本衝突..."
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    echo "  [警告] 發現 ${CONFLICT_CNT} 個第三方 sysctl 文件可能互相覆寫:${CONFLICT_FILES}"
    ISSUES=$((ISSUES + 1)); NEED_CONFLICT_CLEAN=1; NEED_SYSCTL_FIX=1
  else
    echo "  [正常] 未發現多份互相衝突的 sysctl 規則。"
  fi
  if [ "$DET_HY2" -eq 1 ] && [ "$CUR_RMEM" -lt 4194304 ]; then
    echo "  [嚴重] hy2/UDP 運行中，但 rmem_max 僅 $((CUR_RMEM / 1024)) KB (< 4 MB)，易觸發 QUIC 丟包！"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  elif [ "$RAM_MB" -le 4800 ] && [ "$CUR_RMEM" -gt 16777216 ]; then
    echo "  [警告] 4GB 以下機型 rmem_max=$((CUR_RMEM / 1048576)) MB 偏大，高併發易引發 Bufferbloat 或內存壓力。"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    echo "  [正常] rmem_max=$((CUR_RMEM / 1024)) KB / wmem_max=$((CUR_WMEM / 1024)) KB。"
  fi
  if [ "$CUR_NOTSENT" -gt 131072 ]; then
    echo "  [建議] tcp_notsent_lowat 未收斂 (${CUR_NOTSENT})，收斂至 16384 可降低排隊延遲。"
    NEED_SYSCTL_FIX=1
  fi

  echo "[2/6] 檢查 UDP 內核丟包 (hy2 關鍵指標)..."
  UDP_STATS=$(awk '/^Udp:/{if(n++) print $0}' /proc/net/snmp 2>/dev/null)
  if [ -n "$UDP_STATS" ]; then
    UDP_IN_ERR=$(echo "$UDP_STATS" | awk '{print $4}')
    UDP_RCV_ERR=$(echo "$UDP_STATS" | awk '{print $6}')
    UDP_SND_ERR=$(echo "$UDP_STATS" | awk '{print $7}')
    if [ "${UDP_RCV_ERR:-0}" -gt 100 ] || [ "${UDP_IN_ERR:-0}" -gt 500 ]; then
      echo "  [嚴重] 累計 UDP 內核錯誤: InErrors=${UDP_IN_ERR}, RcvbufErrors=${UDP_RCV_ERR}, SndbufErrors=${UDP_SND_ERR}"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
    else
      echo "  [正常] UDP 內核丟包極低 (InErrors=${UDP_IN_ERR:-0}, RcvbufErrors=${UDP_RCV_ERR:-0})。"
    fi
  fi

  echo "[3/6] 檢查 CPU 搶佔 (Steal Time) 與 OOM 歷史..."
  if command -v vmstat >/dev/null 2>&1; then
    CPU_LINE=$(vmstat 1 2 | tail -n 1)
    C_US=$(echo "$CPU_LINE" | awk '{print $13}')
    C_SY=$(echo "$CPU_LINE" | awk '{print $14}')
    C_ID=$(echo "$CPU_LINE" | awk '{print $15}')
    C_ST=$(echo "$CPU_LINE" | awk '{print $17}')
    if [ "${C_ST:-0}" -ge 5 ]; then
      echo "  [嚴重] 母雞 CPU 搶佔偏高: st=${C_ST}% (us=${C_US}% sy=${C_SY}% id=${C_ID}%) → 宿主超售。"
      ISSUES=$((ISSUES + 1))
    elif [ "${C_ID:-100}" -le 15 ]; then
      echo "  [嚴重] CPU 幾乎打滿: us=${C_US}% sy=${C_SY}% id=${C_ID}%。"
      ISSUES=$((ISSUES + 1))
    else
      echo "  [正常] CPU 寬裕 (us=${C_US}% sy=${C_SY}% id=${C_ID}% st=${C_ST}%)。"
    fi
  fi
  OOM_CNT=$(dmesg 2>/dev/null | grep -ci 'out of memory\|killed process' || true)
  if [ "${OOM_CNT:-0}" -gt 0 ]; then
    echo "  [嚴重] 發現 ${OOM_CNT} 次 OOM 殺進程記錄！建議縮小單連接緩衝並添加 Swap。"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    echo "  [正常] 無 OOM 殺進程記錄 (RAM=${RAM_MB}MB, Swap=${SWAP_MB}MB)。"
  fi

  echo "[4/6] 檢查 5 秒實時 TCP 重傳率與 Conntrack..."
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
        echo "  [嚴重] TCP 重傳率高達 ${R_PCT}% (${R_SEG}/${O_SEG}) → 外部線路丟包或 ISP 限速！"
        ISSUES=$((ISSUES + 1))
      else
        echo "  [正常] TCP 重傳率 ${R_PCT}% (${R_SEG}/${O_SEG})。"
      fi
    else
      echo "  [資訊] 5 秒內活躍 TCP 封包少 (${O_SEG:-0})，略過重傳率判定。"
    fi
  fi
  if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
    CT_C=$(cat /proc/sys/net/netfilter/nf_conntrack_count)
    CT_M=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
    CT_PCT=$((CT_C * 100 / (CT_M + 1)))
    if [ "$CT_PCT" -ge 75 ]; then
      echo "  [嚴重] Conntrack 佔用達 ${CT_PCT}% (${CT_C}/${CT_M})！"
      ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
    else
      echo "  [正常] Conntrack 佔用 ${CT_PCT}% (${CT_C}/${CT_M})。"
    fi
  fi

  echo "[5/6] 檢查 V2bX 進程、文件描述符上限與 hy2 限速衝突..."
  if [ "$DET_V2BX" -eq 1 ]; then
    V2_PID=$(pgrep -x V2bX 2>/dev/null | head -n 1 || true)
    if [ -n "$V2_PID" ] && [ -r "/proc/${V2_PID}/limits" ]; then
      FD_SOFT=$(awk '/Max open files/{print $4}' "/proc/${V2_PID}/limits" 2>/dev/null || echo 0)
      if [ "${FD_SOFT:-0}" -lt 65535 ]; then
        echo "  [嚴重] V2bX LimitNOFILE 僅 ${FD_SOFT} (< 65535)，高併發會卡頓或斷連！"
        ISSUES=$((ISSUES + 1)); NEED_FD_FIX=1
      else
        echo "  [正常] V2bX 文件描述符上限充足 (${FD_SOFT})。"
      fi
    fi
    echo "  [資訊] V2bX Cores=${V2BX_CORES:-unknown} | 監聽 UDP=${V2BX_UDP_CNT} / TCP=${V2BX_TCP_CNT}"
    if [ -r "$V2BX_HY2_CONF" ]; then
      echo "  [資訊] ${V2BX_HY2_CONF} 帶寬設定："
      grep -Ei 'ignoreClientBandwidth|up:|down:|bandwidth' "$V2BX_HY2_CONF" 2>/dev/null | sed 's/^/         /' | head -n 6 || true
    fi
  else
    echo "  [資訊] 未偵測到運行中的 V2bX 進程。"
  fi

  echo "[6/6] 檢查網卡 MTU 與住宅寬頻適配..."
  MTU_PROBE=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 0)
  if [ "$IFACE_MTU" -lt 1500 ] && [ "$MTU_PROBE" -eq 0 ]; then
    echo "  [警告] 網卡 MTU=${IFACE_MTU} (住宅 PPPoE 常見) 但未開 tcp_mtu_probing！"
    ISSUES=$((ISSUES + 1)); NEED_SYSCTL_FIX=1
  else
    echo "  [正常] 網卡 MTU=${IFACE_MTU}, tcp_mtu_probing=${MTU_PROBE}。"
  fi

  echo ""
  echo "================ 診斷結論 ================"
  if [ "$ISSUES" -eq 0 ]; then
    echo "[結論] 本機硬體、緩衝區、UDP 丟包與 V2bX 均無異常。"
    echo "       若大陸 hy2 仍卡，請用選單 7 測三網回程，並排查大陸 UDP QoS 與面板限速對撞。"
  else
    echo "[結論] 共發現 ${ISSUES} 項可優化或需關注的問題。"
  fi

  if [ "$NEED_SYSCTL_FIX" -eq 1 ] || [ "$NEED_FD_FIX" -eq 1 ] || [ "$NEED_CONFLICT_CLEAN" -eq 1 ]; then
    echo ""
    echo "建議修復項目："
    [ "$NEED_CONFLICT_CLEAN" -eq 1 ] && echo "  - 歸檔清理衝突的第三方 sysctl 文件"
    [ "$NEED_FD_FIX" -eq 1 ] && echo "  - 提高 V2bX systemd LimitNOFILE 至 1048576"
    [ "$NEED_SYSCTL_FIX" -eq 1 ] && echo "  - 套用自適應單一乾淨 sysctl 配置"
    echo ""
    read -r -p "是否確認執行上述修復？[Y/n]: " DO_FIX
    DO_FIX="${DO_FIX:-Y}"
    case "$DO_FIX" in
      y|Y)
        require_root || return 1
        [ "$NEED_CONFLICT_CLEAN" -eq 1 ] && archive_conflicting_sysctls
        if [ "$NEED_FD_FIX" -eq 1 ] && [ -d /etc/systemd/system ]; then
          mkdir -p /etc/systemd/system/V2bX.service.d
          printf '[Service]\nLimitNOFILE=1048576\n' > /etc/systemd/system/V2bX.service.d/limits.conf
          systemctl daemon-reload 2>/dev/null || true
          echo "[OK] 已更新 V2bX LimitNOFILE=1048576 (重啟生效: systemctl restart V2bX)。"
        fi
        [ "$NEED_SYSCTL_FIX" -eq 1 ] && run_tuning
        ;;
      *) echo "[INFO] 已略過修復。" ;;
    esac
  fi
}

# ==========================================================
# Module 2: Adaptive Network Tuning & Mode Switcher (bbr #3)
# ==========================================================
run_tuning() {
  require_root || return 1
  echo ""
  echo "=== 步驟 1/4: 選擇節點角色 ==="
  echo "1) 數據中心直連 / 落地機 (如 ISIF / 一般 VPS)"
  echo "2) 中轉機 / 入口機 (Realm/GOST/轉發：開 ip_forward + 擴容 conntrack)"
  echo "3) ISP 家庭/住宅寬頻節點 (防突發保守緩衝 + MTU 探測，適配不對稱上傳/PPPoE)"
  DEF_ROLE=1; [ "$DET_RELAY" -eq 1 ] && DEF_ROLE=2
  read -r -p "請選擇 [1-3，默認 ${DEF_ROLE}]: " ROLE_CHOICE
  ROLE_CHOICE="${ROLE_CHOICE:-$DEF_ROLE}"
  case "$ROLE_CHOICE" in 1|2|3) ;; *) ROLE_CHOICE=1 ;; esac

  echo ""
  echo "=== 步驟 2/4: 選擇協議模式 (隨時可重跑切換) ==="
  echo "1) 純 Hysteria2 / TUIC (UDP/QUIC)"
  echo "2) 純 VLESS / Trojan / SS / Snell (TCP)"
  echo "3) 雙協議兼容模式 (hy2 + VLESS 混跑或隨時切換，推薦)"
  DEF_PROTO=3
  [ "$DET_HY2" -eq 1 ] && [ "$DET_TCP" -eq 0 ] && DEF_PROTO=1
  [ "$DET_HY2" -eq 0 ] && [ "$DET_TCP" -eq 1 ] && DEF_PROTO=2
  read -r -p "請選擇 [1-3，默認 ${DEF_PROTO}]: " PROTO_CHOICE
  PROTO_CHOICE="${PROTO_CHOICE:-$DEF_PROTO}"
  case "$PROTO_CHOICE" in 1|2|3) ;; *) PROTO_CHOICE=3 ;; esac

  detect_bandwidth

  echo ""
  echo "=== 步驟 3/4: Xboard 面板單用戶限速 (不限速整機口徑) ==="
  read -r -p "請輸入單用戶限速 Mbps (不限速填 0) [默認 20]: " USER_LIMIT
  USER_LIMIT="${USER_LIMIT:-20}"
  case "$USER_LIMIT" in ''|*[!0-9]*) USER_LIMIT=20 ;; esac

  echo ""
  echo "=== 步驟 4/4: 目標線路延遲 (RTT) ==="
  echo "1) 亞太線路 (台/港/日/新/韓，RTT ~60 ms)"
  echo "2) 歐美跨洋 (美西/美東/歐洲，RTT ~180 ms)"
  echo "3) 自定義 RTT (ms)"
  read -r -p "請選擇 [1-3，默認 1]: " RTT_CHOICE
  RTT_CHOICE="${RTT_CHOICE:-1}"
  case "$RTT_CHOICE" in
    2) RTT_MS=180 ;;
    3)
      read -r -p "請輸入平均 RTT (ms): " RTT_MS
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

  SYSCTL_CONTENT="# Generated by vps-node-ops.sh (v3.1)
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

  echo ""
  echo "=== 即將套用的方案摘要 ==="
  echo "角色 / 協議 : ${ROLE_LABEL} | ${PROTO_LABEL}"
  echo "UDP/Core上限: $((CORE_MAX / 1048576)) MB | TCP單線上限: $((TCP_MAX / 1048576)) MB"
  echo "隊列深度    : backlog=${BACKLOG}, somaxconn=${SOMAXCONN}"
  read -r -p "確認寫入並套用至 ${CONF_FILE}？[Y/n]: " CONFIRM
  CONFIRM="${CONFIRM:-Y}"
  case "$CONFIRM" in y|Y) ;; *) echo "[INFO] 已取消。"; return 0 ;; esac

  scan_sysctl_conflicts
  if [ "$CONFLICT_CNT" -gt 0 ]; then
    echo "[WARN] 發現其他 sysctl 文件可能覆寫緩衝區:${CONFLICT_FILES}"
    read -r -p "是否備份移走衝突文件？[Y/n]: " CLEAN_C
    CLEAN_C="${CLEAN_C:-Y}"
    case "$CLEAN_C" in y|Y) archive_conflicting_sysctls ;; esac
  fi

  mkdir -p /etc/sysctl.d "$BAK_DIR"
  TMP_FILE=$(mktemp)
  printf '%s\n' "$SYSCTL_CONTENT" > "$TMP_FILE"
  if [ -f "$CONF_FILE" ] && cmp -s "$TMP_FILE" "$CONF_FILE"; then
    echo "[OK] ${CONF_FILE} 已是最新。"
    rm -f "$TMP_FILE"
  else
    [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "${BAK_DIR}/99-vps-node-ops.conf.$(date +%Y%m%d%H%M%S)"
    mv -f "$TMP_FILE" "$CONF_FILE"
    chmod 644 "$CONF_FILE"
    echo "[OK] 已寫入 ${CONF_FILE}"
  fi
  sysctl -p "$CONF_FILE" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
  echo "[OK] sysctl 已即時生效。"
}

# ==========================================================
# Module 3: New Monthly VPS One-Stop SOP
# ==========================================================
run_new_vps_sop() {
  require_root || return 1
  echo ""
  echo "=== 新機開局一鍵整合 SOP (取代 tcp.vpsing.de + 多腳本疊加) ==="

  read -r -p "1) 安裝基礎依賴 (sudo curl wget ca-certificates iproute2 procps)? [Y/n]: " S1
  S1="${S1:-Y}"
  if [ "$S1" = "y" ] || [ "$S1" = "Y" ]; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y sudo curl wget ca-certificates iproute2 procps
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y sudo curl wget ca-certificates iproute procps-ng
    fi
  fi

  read -r -p "2) 設置 IPv4 優先 (/etc/gai.conf)? [Y/n]: " S_IP
  S_IP="${S_IP:-Y}"
  [ "$S_IP" = "y" ] || [ "$S_IP" = "Y" ] && run_ipv4_priority

  read -r -p "3) 執行 DNS 淨化 (鎖定 1.1.1.1 + 8.8.8.8)? [Y/n]: " S_DNS
  S_DNS="${S_DNS:-Y}"
  [ "$S_DNS" = "y" ] || [ "$S_DNS" = "Y" ] && run_dns_purify

  read -r -p "4) 安裝 XanMod + BBR v3 別名 (VLESS 用，純 hy2 可選 N)? [y/N]: " S2
  S2="${S2:-N}"
  [ "$S2" = "y" ] || [ "$S2" = "Y" ] && run_bbr_v3_installer

  read -r -p "5) 立即安裝 V2bX 節點端? [Y/n]: " S3
  S3="${S3:-Y}"
  if [ "$S3" = "y" ] || [ "$S3" = "Y" ]; then
    wget -N "https://raw.githubusercontent.com/Sakawat-hossain/V2bX/main/V2bX-script-master/install.sh" && bash install.sh
  fi

  read -r -p "6) 立即執行自適應網絡調優 (推薦雙協議模式)? [Y/n]: " S4
  S4="${S4:-Y}"
  if [ "$S4" = "y" ] || [ "$S4" = "Y" ]; then
    detect_env
    run_tuning
  fi

  read -r -p "7) 立即跑一次三網回程路由測試 (backtrace)? [y/N]: " S5
  S5="${S5:-N}"
  [ "$S5" = "y" ] || [ "$S5" = "Y" ] && run_return_route

  show_ops_urls
}

rollback_tune() {
  require_root || return 1
  if [ -f "$CONF_FILE" ]; then
    rm -f "$CONF_FILE"
    echo "[OK] 已移除 ${CONF_FILE}"
  else
    echo "[INFO] 未發現 ${CONF_FILE}。"
  fi
  sysctl --system >/dev/null 2>&1 || true
  echo "[OK] 已重新載入系統 sysctl。"
}

# ==========================================================
# Main Menu
# ==========================================================
detect_env
echo "=========================================="
echo "  VPS 節點運維與卡頓診斷工具 v3.1"
echo "  硬體: ${CPU_CORES} vCPU | ${RAM_MB} MB RAM | Swap ${SWAP_MB} MB | MTU ${IFACE_MTU}"
echo "  內核: ${KERNEL_VER} (CC=${CUR_CC}, Qdisc=${CUR_QDISC})"
echo "  偵測: V2bX=${DET_V2BX}(${V2BX_CORES:-none}) | hy2=${DET_HY2} | TCP=${DET_TCP} | 中轉=${DET_RELAY}"
echo "=========================================="
echo "1) 老機子深度卡頓診斷 + 確認後修復"
echo "2) 自適應網絡調優 / 切換 (原 bbr #3：落地/中轉/住宅ISP × hy2/VLESS/雙協議)"
echo "3) 新機開局一鍵 SOP (依賴 -> IPv4 -> DNS -> BBRv3 -> V2bX -> 調優 -> 網址清單)"
echo "4) DNS 淨化 / 抗污染 (原 bbr #5)"
echo "5) IPv4 / IPv6 優先級設置 (原 bbr #7 / 原第一腳本)"
echo "6) 伺服器帶寬測速 (原 bbr #20)"
echo "7) 中國三網回程路由測試 (原 bbr #24: backtrace)"
echo "8) 安裝 XanMod + BBR v3 別名 (原 bbr #1)"
echo "9) 顯示上線常用網址 (Itdog / Cloudflare) 與還原選項"
echo "0) 退出"
read -r -p "請選擇 [0-9]: " MAIN_CHOICE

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
    read -r -p "需要移除本腳本 sysctl 配置並還原嗎？[y/N]: " RB
    [ "$RB" = "y" ] || [ "$RB" = "Y" ] && rollback_tune
    ;;
  0) exit 0 ;;
  *) echo "[INFO] 無效選項，已退出。" ;;
esac
