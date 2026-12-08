# Xiaomi 17 Ultra (`nezha`) Custom Kernel

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5 / HyperOS 4）** 的 `android16-6.12` GKI + `MiCode/Xiaomi_Kernel_OpenSource`（`popsicle-w-oss`）內核自動編譯專案。

整合 **KernelSU-Next（不含 SUSFS）**、效能、省電與進階功能，透過 GitHub Actions 產出 **ARM64-v8a Boot-only AnyKernel3 刷機包**。

---

## 專案規格

| 項目 | 規格 |
| :--- | :--- |
| **目標機型** | Xiaomi 17 Ultra（`nezha`），相容小米 17 系列 SM8850（`nezha` / `popsicle` / `pandora` / `pudding`） |
| **系統環境** | HyperOS 4（Android 16 / `android16-6.12` GKI，`android16-5` KMI） |
| **基礎內核** | `android16-6.12-2026-03`（6.12.69，預設）或 `android16-6.12-2025-06`（6.12.23，對應 MiCode `ACK_SHA`） |
| **MiCode 參考來源** | [`MiCode/Xiaomi_Kernel_OpenSource`](https://github.com/MiCode/Xiaomi_Kernel_OpenSource/tree/popsicle-w-oss) 分支 `popsicle-w-oss` |
| **編譯工具鏈** | AOSP LLVM Clang 19 (`r536225`) + LLD + Rust 1.82 + `gendwarfksyms` KMI 路徑重映射 |
| **Root 方案** | [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next)（預設 `v3.4.2`，**明確不含 SUSFS**） |
| **刷機包格式** | Boot-only AnyKernel3（內建 ARM64-v8a `busybox` / `magiskboot` / `magiskpolicy`，適配 SM8850 純 64 位元架構） |

---

## 整合特性

### 1. 小米 SM8850（`nezha` / `popsicle-w-oss`）相容性
- **DRM Clone Validation 修正**：繞過 `drm_atomic_check_valid_clones()` 嚴格檢查，確保小米 SM8850 顯示管線正常初始化。
- **Xiaomi DMV Vendor Hooks**：於未內建該 hook 的 6.12 基準版本自動補齊並匯出 `android_vh_handle_*` tracepoints（6.12.69 已上游內建時自動跳過）。
- **內建 `CONFIG_RFKILL=y`**：對齊小米 SM8850 原廠 boot 內核基準配置。
- **MiCode 元資料追蹤**：編譯時自動拉取 `MiCode/Xiaomi_Kernel_OpenSource` (`popsicle-w-oss`) 並於刷機包內寫入 `MICODE_REF.txt`（含 commit SHA、`ACK_SHA`、`popsicle_perf.bzl`）。

### 2. KernelSU-Next（不含 SUSFS）
- 整合官方 `KernelSU-Next/KernelSU-Next`，自動修正 Linux 6.12 `O=out` 離樹編譯時 `KSU_KERNEL_DIR` 路徑解析問題。
- 啟用 `headers_install` 以完整支援 KernelSU-Next `preinit` 機制。
- **明確排除 SUSFS**：不含任何 SUSFS 補丁或 `CONFIG_KSU_SUSFS*` 設定，保持低開銷與高穩定性。

### 3. 效能優化
- **ADIOS I/O 排程器**：啟用並預設使用 `CONFIG_MQ_IOSCHED_ADIOS`，降低 UFS 讀寫延遲。
- **LZ4 1.10.0 + ZSTD 1.5.7**：升級 ZRAM 壓縮演算法，提升記憶體壓縮吞吐與響應速度。
- **編譯優化**：`CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y` + Clang 19 `-O2`。

### 4. 省電優化
- **Re-Kernel + Re-Kernel Netlink**：配合 Freezer / NoActive 等墓碑模組，避免凍結應用被無謂喚醒。
- **省電工作佇列**：啟用 `CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`。
- **預設 CUBIC 擁塞控制**：行動網路下功耗更低且更穩定（同時內建 BBR / TCP Brutal / Vegas / NV / Westwood / HTCP，可隨時動態切換）。

### 5. 進階功能
- **Baseband-guard（核心級基帶保護）**：啟用 `CONFIG_BBG=y` 並掛載至 LSM（`selinux,baseband_guard`），防止對非用戶分區的意外或惡意寫入。
- **Mountify 支援**：開啟 `CONFIG_TMPFS_XATTR=y` 與 `CONFIG_TMPFS_POSIX_ACL=y`。
- **進階網路支援**：完整啟用 Netfilter / IPSet / IPv6 NAT，並套用 `config_data` VINTF 隱藏補丁避免開機跳出「設備內部出現問題」提示。
- **安全修補**：內建 CVE-2026-43499 (`rtmutex`) 修復檢查。
- **選配開關**：可於 GitHub Actions 介面一鍵開啟 KPM (`KPatch-Next`) 或切換預設 BBR。

---

## 如何使用 GitHub Actions 編譯

1. 前往本倉庫的 **[Actions](https://github.com/wen2297/xiaomi-17-ultra-kernel/actions)** 頁面。
2. 選擇 **Build Xiaomi 17 Ultra (nezha) Kernel**，點擊 **Run workflow**。
3. 依需求調整參數（預設即為小米 17 Ultra `nezha` 完整推薦配置，不含 SUSFS）。
4. 編譯完成後可於該次執行的 **Artifacts** 或倉庫的 **[Releases](https://github.com/wen2297/xiaomi-17-ultra-kernel/releases)** 頁面下載 `AnyKernel3-Xiaomi17Ultra-nezha-*.zip`。

---

## 刷入與安全注意事項

- 本刷機包採用 **Boot-only** 安全設計：僅解包並替換作用中 `boot` 分區內的 `Image`，**絕不修改** `vendor_boot`、`dtbo`、`init_boot`、`vbmeta` 或 `super`。
- 刷入前請務必透過 `dd` 或 Fastboot 備份目前系統的原廠 `boot.img`，以便必要時還原。
- 推薦透過 **KernelSU-Next Manager**、**Horizon Kernel Flasher**、**Franco Kernel Manager** 或支援 SM8850 的 Recovery 刷入 AnyKernel3 壓縮包。
