# Xiaomi 17 Ultra (`nezha`) Custom Kernel

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5 / HyperOS 4）** 的 `android16-6.12` GKI + `MiCode/Xiaomi_Kernel_OpenSource`（`popsicle-w-oss`）內核自動編譯專案。

整合 **官方 KernelSU（`tiann/KernelSU`，不含 SUSFS）**、效能、省電與進階功能，並內建 **Nezha SM8850 Adaptive Tuner v1.1.0**（影音極致省電 / 日常流暢省電 / 遊戲高採樣低延遲三模式調教），透過 GitHub Actions 產出 **ARM64-v8a Boot-only AnyKernel3 刷機包**。

---

## 專案規格

| 項目 | 規格 |
| :--- | :--- |
| **目標機型** | Xiaomi 17 Ultra（`nezha`），相容小米 17 系列 SM8850（`nezha` / `popsicle` / `pandora` / `pudding`） |
| **系統環境** | HyperOS 4（Android 16 / `android16-6.12` GKI，`android16-5` KMI） |
| **基礎內核** | `android16-6.12-2026-03`（6.12.69，預設）或 `android16-6.12-2025-06`（6.12.23，對應 MiCode `ACK_SHA`） |
| **MiCode 參考來源** | [`MiCode/Xiaomi_Kernel_OpenSource`](https://github.com/MiCode/Xiaomi_Kernel_OpenSource/tree/popsicle-w-oss) 分支 `popsicle-w-oss` |
| **編譯工具鏈** | AOSP LLVM Clang 19 (`r536225`) + LLD + Rust 1.82 + `gendwarfksyms` KMI 路徑重映射 |
| **Root 方案** | 官方 [KernelSU](https://github.com/tiann/KernelSU)（預設 `v3.3.1`，**明確不含 SUSFS**） |
| **刷機包格式** | Boot-only AnyKernel3（內建 ARM64-v8a `busybox` / `magiskboot` / `magiskpolicy`，適配 SM8850 純 64 位元架構） |

---

## 整合特性

### 1. 小米 SM8850（`nezha` / `popsicle-w-oss`）相容性
- **DRM Clone Validation 修正**：繞過 `drm_atomic_check_valid_clones()` 嚴格檢查，確保小米 SM8850 顯示管線正常初始化。
- **Xiaomi DMV Vendor Hooks**：於未內建該 hook 的 6.12 基準版本自動補齊並匯出 `android_vh_handle_*` tracepoints（6.12.69 已上游內建時自動跳過）。
- **內建 `CONFIG_RFKILL=y`**：對齊小米 SM8850 原廠 boot 內核基準配置。
- **MiCode 元資料追蹤**：編譯時自動拉取 `MiCode/Xiaomi_Kernel_OpenSource` (`popsicle-w-oss`) 並於刷機包內寫入 `MICODE_REF.txt`。

### 2. 官方 KernelSU（`tiann/KernelSU`，不含 SUSFS）
- 整合官方 `tiann/KernelSU`，自動修正 Linux 6.12 `O=out` 離樹編譯時 `KSU_KERNEL_DIR` 路徑解析問題。
- 啟用 `headers_install` 以完整支援 KernelSU `preinit` 機制。
- **明確排除 SUSFS**：不含任何 SUSFS 補丁或 `CONFIG_KSU_SUSFS*` 設定，保持低開銷與高穩定性。

### 3. 效能、省電與網路核心配置（單一來源 `configs/nezha_perf_power.fragment`）
- **效能**：ADIOS I/O 排程器、LZ4 1.10.0 + ZSTD 1.5.7、MGLRU (`CONFIG_LRU_GEN_ENABLED=y`)、Clang 19 `-O2`。
- **省電**：Re-Kernel + Netlink、`CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`、`CONFIG_PM_WAKELOCKS_GC=y`（長開機 wakelock 自動回收）、`teo` cpuidle 深睡調度、預設 `CUBIC` 擁塞控制。
- **進階**：低延遲佇列 `fq_codel`（預設）/ `fq` / `cake`、Baseband-guard (`CONFIG_BBG=y`)、Mountify (`TMPFS_XATTR` / `TMPFS_POSIX_ACL`)、Netfilter/IPSet/IPv6 NAT + VINTF 隱藏補丁、CVE-2026-43499 修復。

### 4. 台灣與中華電信專屬四模式調教模組（`NezhaTuner-SM8850-KSU.zip` v1.2.0）
隨 AnyKernel3 自動打包（亦可於 Release 單獨在官方 KernelSU Manager 刷入）：
- **中華電信（5G / 4G / HiNet 光世代）網路最佳化**：
  - 被動 ECN（`tcp_ecn=2` 非遊戲 / `0` 遊戲）避免台灣舊伺服器與銀行 SYN 丟包卡頓；`tcp_mtu_probing=1` 解決 HiNet PPPoE (1492) 與中華 5G 464XLAT/CLAT MTU 黑洞；IPv6 `optimistic_dad=1` 讓 5G ↔ Wi-Fi 雙棧切換零等待；`tcp_frto=2` + RACK-TLP 抵抗捷運/高鐵/電梯訊號波動；`tcp_keepalive_time=600` + `tcp_autocorking=1`（遊戲時關閉）降低 5G 數據機 RRC 喚醒耗電。
- **四模式智慧切換（零 JVM 輪詢 + 防誤觸遲滯）**：
  - **`video`（台灣影音極致省電）**：YouTube / ReVanced、Hami Video、MOD、巴哈姆特動畫瘋、LINE TV、MyVideo、friDay、KKTV、愛爾達、四季線上、LiTV、Netflix 等；關閉 `input_boost_ms=0`、`cpu0=2`、`cpu6=0`、`top-app uclamp.max=65`。
  - **`tw_eco`（台灣高頻日常 App 省電）**：LINE、Threads、IG、FB、Dcard、PTT（Mo/J/Pi/Be）、巴哈、蝦皮、momo、PChome、酷澎、foodpanda、Uber Eats、高鐵 T-EX、超商/支付/銀行；壓制 WebView 與廣告無謂喚醒 Prime 超大核（`cpu6=0`、`updownmigrate 97 88`、`uclamp.max=75`、`input_boost_ms=25`），保持 120Hz 絲滑且不延遲推播。
  - **`daily`（日常平衡）**：一般 App 維持 `input_boost_ms=40` 與 Prime 休眠。
  - **`game`（遊戲極致模式）**：涵蓋傳說對決、神魔、怪物彈珠、原神、崩鐵、絕區零、鳴潮、PUBG、CODM、三角洲等；動態啟用 SM8850 原生高觸控採樣率與跟手性（`nezha_touchctl`）、`kgsl-3d0/touch_wake=1`、2+6 全核、即時 `tc qdisc replace ... fq` + **BBR** + 關閉 Wi-Fi 節電。
- 在 **KernelSU Manager** 點擊模組 **Action** 按鈕可一鍵循環 `auto → game → tw_eco → daily → video` 並檢視即時系統、中華電信網路參數與硬體觸控暫存器狀態。

---

## 刷入與安全注意事項

- 本刷機包採用 **Boot-only** 安全設計：僅替換作用中 `boot` 分區內的 `Image`，絕不觸碰 `vendor_boot`、`dtbo`、`init_boot`、`vbmeta` 或 `super`。
- 本版本整合 **官方 KernelSU (`tiann/KernelSU`)**，請使用**官方 KernelSU Manager** APP 管理 Root 與模組。
- 刷入前請務必先備份目前系統的原廠 `boot.img`。
