# Xiaomi 17 Ultra (`nezha`) Custom Kernel — HyperOS & AOSP Dual Editions

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5）** 的 `android16-6.12` GKI + `MiCode/Xiaomi_Kernel_OpenSource`（`popsicle-w-oss`）雙版本內核自動編譯專案。

同時提供 **1. 官方澎湃 HyperOS 專用版** 與 **2. 類原生 AOSP / LineageOS 專用版** 兩款核心，均整合 **官方 KernelSU（`tiann/KernelSU`，不含 SUSFS）** 與 **Nezha SM8850 Adaptive Tuner v1.3.0**（Wi-Fi 6/7 穩定低抖動 + 中華電信 4G LTE 防緩衝膨脹 + MGLRU/UFS4.0 防掉幀 + 台灣常用 App 四模式省電與遊戲高採樣率）。

---

## 雙版本內核差異對照

| 項目 | 1. 官方澎湃專用版 (`HyperOS`) | 2. 類原生專用版 (`AOSP`) |
| :--- | :--- | :--- |
| **適用系統** | 小米官方 **HyperOS 4 / HyperOS 3**（台版 / 國行 / 歐版 / 官改） | **LineageOS / PixelOS / Evolution X / YAAP / Paranoid Android** 等類原生 ROM |
| **刷機包檔名** | `AnyKernel3-Xiaomi17Ultra-nezha-HyperOS-*.zip` | `AnyKernel3-Xiaomi17Ultra-nezha-AOSP-*.zip` |
| **版本後綴** | `-android16-5-nezha-hyperos4` | `-android16-5-nezha-aosp` |
| **背景凍結機制** | 啟用 **Re-Kernel + Netlink** (`CONFIG_REKERNEL=y`)，支援小米墓碑 / Freezer / NoActive | **關閉 Re-Kernel**（零 Binder 攔截開銷），純淨使用類原生 Android 16 原生 **cgroup v2 Cached App Freezer** |
| **類原生擴充支援** | 標準澎湃 GKI KMI 安全配置 | 啟用 100% KABI 安全之 **NTSync (`/dev/ntsync`)**（Winlator/Proton 遊戲加速）、`PID_NS` / `IPC_NS` / `USER_NS` / `POSIX_MQUEUE` / `DEVTMPFS`（容器 / Termux chroot）與 `BT_HCIVHCI` |
| **SM8850 驅動相容** | DRM clone 修正 + DMV hooks + `RFKILL=y` + VINTF 隱藏補丁 | **完整保留**（100% 相容類原生 ROM 載入之小米/高通 `vendor_dlkm` 模組） |
| **Root 與檔案系統** | 官方 KernelSU `v3.3.1`（無 SUSFS）+ `NTFS3` 原生讀寫 | 官方 KernelSU `v3.3.1`（無 SUSFS）+ `NTFS3` 原生讀寫 |

---

## 整合核心與系統調教重點（`NezhaTuner-SM8850-KSU.zip` v1.3.0）

### 1. Wi-Fi 6 / Wi-Fi 7 穩定性與防斷流低抖動優化
- **UDP / HTTP3 QUIC 與手遊 UDP 防突發丟包**：將預設 Socket 緩衝提升至 `512 KB`（`rmem_default` / `wmem_default`），消除 YouTube/IG/Threads/蝦皮 QUIC 與《全明星街球派對》/傳說對決 UDP 即時對戰封包因預設 212KB 緩衝不足造成的靜默丟包。
- **高通 Wi-Fi 聚合亂序容忍**：強制 `nf_conntrack_tcp_be_liberal=1`（防止 A-MPDU / MLO 高吞吐微亂序 ACK 被誤判斷流）並延長 UDP NAT 保活時間（`45s / 180s`）。
- **Wi-Fi 傳送佇列防膨脹 & RPS 多核分流**：日常設定 `wlan0 txqueuelen=1000` + `fq_codel`、遊戲收緊至 `500` + `fq`，並自動將 Wi-Fi/4G 收包軟中斷分散至 6 顆能效大核（`rps_cpus=3f`），避開 `cpu6-7` Prime 超大核。
- **雙網隔離與 Mesh 漫遊穩定**：`arp_ignore=1` + IPv4/IPv6 鄰居快取保活（`60s/120s`）；遊戲時雙重關閉 Wi-Fi DTIM / Suspend 休眠（`iw` + `wpa_cli`）。

### 2. 中華電信 4G LTE 防緩衝膨脹與訊號抗波動
- 針對中華 4G LTE 頻寬特性，遊戲模式收緊 `tcp_wmem max=1MB`、`tcp_rmem max=2MB`、`tcp_limit_output_bytes=128KB`（收緊 TSQ 減少 `rmnet_data*` 排隊延遲）、`tcp_notsent_lowat=16KB`、即時掛載 `fq` + **BBR**。
- 日常採用被動 ECN（`tcp_ecn=2` 防台灣銀行/舊站點卡頓）、`tcp_mtu_probing=1`（相容 4G CLAT 與 HiNet PPPoE）、IPv6 `optimistic_dad=1`（4G ↔ Wi-Fi 秒切換）、`tcp_frto=2` + RACK-TLP（捷運/電梯訊號波動不掉速）。

### 3. MGLRU / VM / UFS 4.0 防微掉幀與台灣 App 四模式省電
- **MGLRU 工作集保護（`min_ttl_ms`）**：日常 `1000ms` 防 App 重載、遊戲 `2500ms` 防激戰搶頁掉幀。
- **消除 `kcompactd` 無預警掉幀**：`vm.compaction_proactiveness=0`、`watermark_boost_factor=0`。
- **UFS 4.0 `auto_hibern8` 動態切換** + **TEO cpuidle 深睡** + **`CONFIG_PM_WAKELOCKS_GC=y`**。
- **雙 ROM 自動識別 + 四模式切換**：自動識別 `hyperos` / `aosp`，依前景自動切換 `video`（台灣影音省電）、`tw_eco`（LINE/Threads/IG/蝦皮/momo/Dcard/PTT/銀行 120Hz 省電）、`daily`（日常平衡）、`game`（含《全明星街球派對》、傳說對決、原神、鳴潮等，動態鎖定 SM8850 `/dev/xiaomi-touch` 高觸控採樣率與跟手性）。

---

## 刷入與安全注意事項

- **Boot-only 安全設計**：僅替換作用中 `boot` 分區內的 `Image`，絕不觸碰 `vendor_boot`、`dtbo`、`init_boot`、`vbmeta` 或 `super`。刷入前仍建議先備份目前系統的 `boot.img`。
- 請搭配安裝**官方 KernelSU Manager** APP；點擊模組 **Action** 按鈕可一鍵循環 `auto → game → tw_eco → daily → video` 並檢視即時 ROM 類型、Wi-Fi/4G 佇列、MGLRU 與硬體觸控暫存器狀態。
