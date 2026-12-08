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
- **省電**：Re-Kernel + Netlink、`CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`、預設 `CUBIC` 擁塞控制。
- **進階**：低延遲佇列 `fq_codel`（預設）/ `fq` / `cake`、Baseband-guard (`CONFIG_BBG=y`)、Mountify (`TMPFS_XATTR` / `TMPFS_POSIX_ACL`)、Netfilter/IPSet/IPv6 NAT + VINTF 隱藏補丁、CVE-2026-43499 修復。

### 4. 智慧三模式調教模組（`NezhaTuner-SM8850-KSU.zip` v1.1.0）
隨 AnyKernel3 自動打包（亦可於 Release 單獨在官方 KernelSU Manager 刷入）：
- **零 JVM 輪詢守護程式**：使用零開銷 `getprop` + 輕量 `topResumedActivity` 與 2 次防誤觸遲滯（短暫開啟通知欄或遊戲工具箱不退出遊戲模式）。
- **影音極致省電模式（`video`）**：偵測 YouTube / Bilibili / Netflix / 動畫瘋 / 抖音 / 本地播放器時，關閉 `input_boost_ms=0`、`cpu0 min_cpus=2`、`cpu6 min_cpus=0`、`top-app uclamp.max=65`、`updownmigrate 98 90`。
- **日常流暢省電模式（`daily`）**：滑社群與瀏覽器維持 `input_boost_ms=40` 與 120Hz 流暢感，Prime 雙超大核完全休眠、即時 `tc qdisc replace ... fq_codel` + `CUBIC`、Wi-Fi 省電開啟、ADIOS `20ms` 批次省電。
- **遊戲極致模式（`game`）**：
  - **高採樣率與極致跟手性**：靜態 ARM64 `nezha_touchctl` 動態查詢 SM8850 `/dev/xiaomi-touch`（`TOUCH_IOC_COMMON_DATA`）最大值並啟用 `MODE_GAME_MODE (0)` + `MODE_ACTIVE_MODE (202)` + `TOUCH_ACTIVE_MODE (1)` + `REPORT_RATE` / `UP_THRESHOLD` / `AIM_SENSITIVITY` / `TAP_STABILITY`，同步開啟 `kgsl-3d0/touch_wake=1` 與 `input_boost_ms=120`。
  - **幀率穩定**：2+6 全核待命、`top-app uclamp.min=20` + `latency_sensitive=1`（相容 `/dev/cpuctl` 與 cgroup v2 `/sys/fs/cgroup`）、WALT `sched_boost=1` / `sched_low_latency=1` / `updownmigrate 65 50`、ADIOS `8ms/1ms`。
  - **遊戲網路穩定**：即時對作用中 `wlan0` / `rmnet_data*` 執行 `tc qdisc replace ... root fq` 搭配 **BBR**、`tcp_notsent_lowat=16384`、`tcp_low_latency=1`、`tcp_ecn=0` 並透過 `iw` / `wpa_cli` 關閉 Wi-Fi 節電模式。
- 在 **KernelSU Manager** 點擊模組 **Action** 按鈕可一鍵在 `auto → game → daily → video` 間切換並檢視即時系統與硬體觸控暫存器狀態。

---

## 刷入與安全注意事項

- 本刷機包採用 **Boot-only** 安全設計：僅替換作用中 `boot` 分區內的 `Image`，絕不觸碰 `vendor_boot`、`dtbo`、`init_boot`、`vbmeta` 或 `super`。
- 本版本整合 **官方 KernelSU (`tiann/KernelSU`)**，請使用**官方 KernelSU Manager** APP 管理 Root 與模組。
- 刷入前請務必先備份目前系統的原廠 `boot.img`。
