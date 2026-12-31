# VPS Node Ops 7.0 RC7

**預發佈版本，供隔離測試。** [下載 RC7 原始測試包](dist/vps-node-ops-7.0-rc7.zip) · [ZIP 校驗碼](dist/SHA256SUMS) · [更新紀錄](CHANGELOG.md)

| 日間 | 夜間 |
|---|---|
| ![日間模擬畫面](lightHome.png) | ![夜間模擬畫面](darkHome.png) |

僅執行已核實的本機檔案。使用此分支原始碼時，在專案根目錄執行以下指令。

```bash
sha256sum -c SHA256SUMS && env -u BASH_ENV bash "$PWD/vps-node-ops.sh" check
```

## 互動模式

解壓後先核實來源及 sha256sum -c SHA256SUMS。隔離 Linux 以普通帳戶執行，使用 Bash 和 /usr/bin/python3 3.9 以上。避免 BASH_ENV 在啟動前改變路徑。

    env -u BASH_ENV bash "$PWD/vps-node-ops.sh"

首頁按 1 體檢、2 查看限速、3 隱藏輸入地址、4 查看歷史、5 儲存樣本、6 確認出口測速、7 系統資訊、8 維護指引。按 A 切換行距，0 離開。報告按 Enter 翻頁，P 上頁，Q 返回。按鍵後按 Enter 確認。

## SSH 日夜配色

預設跟香港時間 UTC+8，每次重繪選單或報告頁面時套用。07:00 至 18:59 為淺色，其餘時間為深色。停留等候輸入時不會自動重畫。首頁 T 循環切換自動、淺色及深色，僅限本次執行。以下環境變數可自訂啟動設定。

    OPS_LIGHT=08:30-20:00 bash vps-node-ops.sh
    OPS_THEME=dark bash vps-node-ops.sh
    OPS_THEME=light bash vps-node-ops.sh

時段格式 HH:MM-HH:MM，支援跨午夜，無效或起止相同則回到預設。OPS_COLOR 支援 true、256、16、none。NO_COLOR、TERM=dumb 或管道輸出停用顏色。字級、字型及終端邊緣背景由 SSH 客戶端控制。彩色像素 M 只在寬鬆行距、至少 30 欄及 28 行的彩色首頁顯示。PNG 使用模擬數據，部分功能畫面為節錄示意。

## 使用界線

check 採樣 3 秒，system 顯示系統狀態。limits、match 只讀當前網絡命名空間，tc 最多 16 個介面，每類最多 24 項。缺少權限、隱藏核心資料、自訂表或路徑、複雜 YAML 仍可令結果不完整。nft 單位換算以 1024 為假設，Mbps 使用十進制。組名、規則累計數、Agent 快照、面板設定均不能單獨證明個別帳戶限速。仍需同帳戶、方向、協議、IP 家族與時段的端到端測試及計數差值。

guard 顯示本帳戶歷史，record 寫入一個短樣本。保留 24 小時內最多 288 筆及 300 秒時鐘回撥容差。optional 內是未啟用使用者單元。speed 僅普通帳戶確認後向 Cloudflare 請求下載共 250 MB 和上載 2 MiB，會暴露出口 IP。未收到成功 HTTP 回應不報有效吞吐量。

退出碼 0 完成、1 失敗、2 取消或參數錯誤、3 權限、4 依賴、5 部分資料、130 中斷。5 不能解讀為節點故障或不限速。

## 版本管理

僅管理 ~/.local/bin/ops 和 ~/.local/state/vps-node-ops。在執行候選檔之前先從可信來源獨立核對 SHA-256。install 或 update 要用新版候選檔啟動，第二個參數為程式 SHA-256。PLAN 會建立目錄、取鎖及整理待完成交易，再輸入動作名稱才會更換程式。中斷先使用完整候選檔的 recover。rollback 僅回到上一筆交易之前，連續執行會在版本間切換。首次安裝後回退會刪除副本。未受管舊備份保留，受管版本最多 10 個含首個基準。

安裝、更新、記錄要求 20 MiB 空間及檔案系統有提供時的 100 個 inode。statvfs 不能保證用戶配額足夠。恢復、回退仍需實際寫入空間。主目錄可解析符號連結，仍拒絕群組可寫目錄。沒有改動舊版 timer、系統 ops、DNS、sysctl 或限速設定。v6.4 的 timer 仍可能自行調參。

## 測速期間比較計數

在限速來源頁按 W 再按 Enter，或在命令列執行下列指令。

    env -u BASH_ENV bash "$PWD/vps-node-ops.sh" watch

看到開始提示後，立即用同一測試帳戶在另一部裝置經目標節點測速。程式會等 15 秒才讀取第二組計數。採樣並非原子操作，實際間隔會稍長。watch 不連接外部測速站，不輸出或儲存規則原文。無可比較計數時直接返回。Q 回原本報告，重新進入 2 可更新靜態資料。

- nft 讀取 inet mv_rategate 及 ip、inet、ip6 的 relay_ul，按表及規則 handle 配對，只比較緊接 drop 前的匿名封包計數。缺少緊鄰匿名計數或識別資料時，只跳過受影響規則並報告數量。limits 和 watch 使用 #handle，附可辨認的 @rg_* 引用。丟棄 bytes 僅於兩次均有讀數時顯示。無法涵蓋所有動態集合或間接跳轉。
- tc 讀取最多 16 個介面的 class，列出發送位元組、丟包及超限次數。支援 :1、1: 等類別編號。沒有 Sent 統計的項目會獨立略過並提示資料不完整。超限也可能只延遲發送。兩類資料共顯示最多 128 筆。
- 已偵測到的規則變更、計數倒退或缺樣不計差值。同一識別碼被重用、集合變更、計數重設後回升仍可能無法識別。共享流量無法歸因至某個帳戶。零增量亦不能排除其他限速來源。


程式按各資料來源讀取完成的單調時鐘時間戳計算秒數。tc 參考 Mbps 為發送位元組差值 × 8 ÷ 實際相隔秒數 ÷ 1,000,000，代表整個類別的平均發送速率。nft 顯示丟棄的封包及位元組。部分項目略過時，watch 退出碼為 5。

當核心模組及 /boot/config-* 無法確認 nf_tables 時，會唯讀檢查 /proc/config.gz。壓縮檔上限 1 MiB，解壓後上限 4 MiB。讀取失敗會交代原因，程式不會自行載入模組。

## 使用者計時器與登出

optional 內的 systemd --user timer 依賴使用者管理器。最後一次登出後管理器可能停止，登入前亦可能未啟動。可先查詢 loginctl show-user "$USER" -p Linger。若隔離機確實需要開機及登出後繼續採樣，由管理員評估後才執行 loginctl enable-linger "$USER"。這會影響該帳戶的其他使用者服務，腳本不會代為設定。以 systemctl --user list-timers --all 及重新登入後的 guard 時間戳核對採樣有否持續。
