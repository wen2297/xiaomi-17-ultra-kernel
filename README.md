# Xiaomi 17 Ultra (`nezha`) Custom Kernel — Minimal `cctv18` 6.12 GKI + KMI-Safe BBRv3 + NezhaTuner v2.3.0

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5）** 的 `android16-6.12` GKI（HyperOS 4 / `6.12.69`、HyperOS 3 / `6.12.23`）自動化編譯與配套調教模組倉庫。

採 **No-KSU（Pure Boot）** 極簡架構：不內建 KernelSU、保留裝置 `init_boot` 既有 Root（KernelSU LKM / APatch / Magisk），避免雙重鉤子衝突，專為 **電腦端 `magiskboot` 重打包原廠 `boot.img`** 或 **原版 Kernel Flasher / Horizon Kernel Flasher** 設計。

---

## 核心特色

1. **極簡 `cctv18` `android16-6.12` GKI 管線**
   - 來源：`cctv18/android_gki_kernel_common`（預設 `android16-6.12-2026-03` = `6.12.69` / `KMI6-HyperOS4`；備選 `android16-6.12-2025-06` = `6.12.23` / `KMI5-HyperOS3`）。
   - 嚴格維持 **`LTO_NONE` + `GENDWARFKSYMS --stable` + `DWARF5` + `RFKILL=m` + `ZRAM=m`**，並確認 **`CONFIG_EROFS_FS=y`、`CONFIG_EROFS_FS_ZIP=y`、`CONFIG_EROFS_FS_ZIP_LZ4HC=y`**，確保與原廠 `vendor_dlkm` / `system_dlkm` 的 symbol CRC 100% 相符（Layer 1 Gate 亦支援選用 `configs/kmi_expected_crc.txt` 逐行比對 CRC）。
   - KMI-Safe 精簡：`CC_OPTIMIZE_FOR_PERFORMANCE`（`-O2`）、`CPU_IDLE_GOV_TEO=y`、`WQ_WATCHDOG=n`、`PID_IN_CONTEXTIDR=n`，保留 `SOFTLOCKUP_DETECTOR=y`、`KASAN_HW_TAGS=y`、`KFENCE=y`、`CONFIG_DEFAULT_CUBIC=y` 與 `CONFIG_DEFAULT_FQ_CODEL=y`。
   - 原生內建：`cubic` / `bbr` / `westwood` + `fq_codel` / `fq` / `fq_pie` / `cake` + `MGLRU`。
   - 必要補丁：小米 SM8850 DRM clone validation bypass 與舊版 `6.12.23` DMV debug hooks（嚴格 `-F 0` 零模糊套用）。

2. **獨立零 ABI 侵入 KMI-Safe BBRv3（`tcp_bbr3`）**
   - 由工作流 `bbrv3_enable` 開關獨立控制（預設 `true`），僅新增 [tcp_bbr3.c](patches/net/tcp_bbr3.c) 與註冊至 `net/ipv4/Kconfig`、`net/ipv4/Makefile`。
   - 完全不修改任何核心網路結構體或匯出符號；`struct bbr3` 以 `BUILD_BUG_ON` 鎖定 `<= ICSK_CA_PRIV_SIZE`（104 bytes）完整內嵌。
   - 支援 `/sys/module/tcp_bbr3/parameters/` 執行期調參、Loss / ECN CE 分流折扣與每輪（per-round）`inflight_hi` 節流。
   - 核心開機預設維持 `cubic + fq_codel`，交由 `NezhaTuner v2.3.0` 依設定一次性切換為 `bbr3 + fq`（無則退回 `bbr`）。

3. **可選功能開關（預設關閉，穩健驗證後單獨開啟）**
   - `adios_enable`：ADIOS I/O 排程器（自動偵測分支是否支援）。
   - `lz4_zstd_enable`：`cctv18` 6.12 版 LZ4 1.10.0（ARMv8 ASM）+ ZSTD 1.5.7 補丁。

4. **四層防死機保護網**
   - **第 1 層**：Pre-Flight `.config` 紅線檢查（含 `EROFS_FS_ZIP_LZ4HC=y`）+ `Image` 大小/格式 + `vmlinux.symvers`（`vendor_data_pad` CRC 與選用 `configs/kmi_expected_crc.txt`）驗證。
   - **第 2 層**：CI **QEMU ARM64** 實機開機冒煙測試（驗證 `NEZHA_QEMU_BOOT_OK`、`cubic/bbr/westwood`、啟用時實測 `bbr3 <-> cubic` sysctl 切換與零 Panic/Oops）。
   - **第 3 層**：AnyKernel3 鎖死 `nezha` + 嚴格 `boot`-only（`split_boot; flash_boot;`，不碰 `init_boot` / `vbmeta` / `ramdisk`），刷前強制備份當前 `boot` 分區至 `/data/adb/nezha_backups/` 與 `/sdcard/Download/nezha_backups/`（保留最新 3 份）。
   - **第 4 層**：`NezhaTuner v2.3.0` 開機循環熔斷看門狗（連續 2 次開機未撐過 60 秒自動停用並釋放舊 MCA 投票）。

5. **NezhaTuner v2.3.0 輕量級配套模組（獨立安裝、零背景輪詢）**
   - 獨立產出 `NezhaTuner-SM8850-KSU.zip`，相容任何 `init_boot` Root（KernelSU LKM / APatch / Magisk）。
   - 採 **12 鍵統一設定＋一次性 `--apply` 套用即退出** 架構（移除充電/MCA 控制、45 秒 `TICK` 輪詢、`events.fifo`、前景 App 清單與與 ROM 重疊之調度參數）。
   - 專注保留硬體與底層控制：`nezha_touchctl` 觸控（300Hz／濕手／邊緣防誤觸）、TCL M10 `mi_disp` 純手動 HBM/CABC/DC、徠卡變焦環 `focus_ring_bridge` 映射（唯一可選背景行程，進相機自動暫停）、一次性 `bbr3 + fq`／中華電信 CGNAT/464XLAT 優化（僅活躍介面，不動 IMS）、`adios` I/O 排程切換（備份/還原 `orig_io_sched`）與 `post-fs-data.sh` 安全早期 ZRAM `lz4`（無 `swapoff`、無阻塞迴圈）。
   - 內建暗色深藍／炭灰 **KernelSU WebUI**（`module/nezha-tuner/webroot/`），無背景輪詢，即時套用 12 項設定並顯示精簡體檢狀態。

---

## 安裝方式

1. **刷入核心**（擇一）：
   - 建議：下載 Release 內未封裝的原始 `Image`，於電腦端以 `magiskboot` 重打包進對應版本的原廠 `boot.img` 後刷入。
   - 或使用原版 Kernel Flasher / Horizon Kernel Flasher 刷入 `AnyKernel3-*.zip`（僅替換 `boot` 分區）。
2. **安裝調教模組**：
   - 於 Root 管理器內獨立安裝 **`NezhaTuner-SM8850-KSU.zip`**，重開機後自動啟用；可於管理器開啟 WebUI 調整 12 項設定，或點擊 Action 循環切換日常網路檔（`bbr3_fq` → `cubic_fq_codel` → `stock`）。

## 開發與本地檢查

```bash
shellcheck -x -S warning scripts/*.sh
shellcheck -S warning module/nezha-tuner/*.sh
node --check module/nezha-tuner/webroot/app.js
```
