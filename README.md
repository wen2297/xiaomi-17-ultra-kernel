# Xiaomi 17 Ultra (`nezha`) Custom Kernel — Minimal `cctv18` 6.12 GKI + KMI-Safe BBRv3 + NezhaTuner v2.2.0

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5）** 的 `android16-6.12` GKI（HyperOS 4 / `6.12.69`、HyperOS 3 / `6.12.23`）自動化編譯與配套調教模組倉庫。

採 **No-KSU（Pure Boot）** 極簡架構：不內建 KernelSU、保留裝置 `init_boot` 既有 Root（KernelSU LKM / APatch / Magisk），避免雙重鉤子衝突，專為 **電腦端 `magiskboot` 重打包原廠 `boot.img`** 或 **原版 Kernel Flasher / Horizon Kernel Flasher** 設計。

---

## 核心特色

1. **極簡 `cctv18` `android16-6.12` GKI 管線**
   - 來源：`cctv18/android_gki_kernel_common`（預設 `android16-6.12-2026-03` = `6.12.69` / `KMI6-HyperOS4`；備選 `android16-6.12-2025-06` = `6.12.23` / `KMI5-HyperOS3`）。
   - 嚴格維持 **`LTO_NONE` + `GENDWARFKSYMS --stable` + `DWARF5` + `RFKILL=m` + `ZRAM=m`**，確保與原廠 `vendor_dlkm` / `system_dlkm` 的 symbol CRC 100% 相符（並於 Layer 1 Gate 檢查 `vendor_data_pad` CRC）。
   - KMI-Safe 精簡：`CC_OPTIMIZE_FOR_PERFORMANCE`（`-O2`）、`CPU_IDLE_GOV_TEO=y`、`WQ_WATCHDOG=n`、`PID_IN_CONTEXTIDR=n`，保留 `SOFTLOCKUP_DETECTOR=y`、`KASAN_HW_TAGS=y`、`KFENCE=y`、`CONFIG_DEFAULT_CUBIC=y` 與 `CONFIG_DEFAULT_FQ_CODEL=y`。
   - 原生內建：`cubic` / `bbr` / `westwood` + `fq_codel` / `fq` / `fq_pie` / `cake` + `MGLRU`。
   - 必要補丁：小米 SM8850 DRM clone validation bypass 與舊版 `6.12.23` DMV debug hooks（嚴格 `-F 0` 零模糊套用）。

2. **獨立零 ABI 侵入 KMI-Safe BBRv3（`tcp_bbr3`）**
   - 由工作流 `bbrv3_enable` 開關獨立控制（預設 `true`），僅新增 [tcp_bbr3.c](patches/net/tcp_bbr3.c) 與註冊至 `net/ipv4/Kconfig`、`net/ipv4/Makefile`。
   - 完全不修改任何核心網路結構體或匯出符號；`struct bbr3` 以 `BUILD_BUG_ON` 鎖定 `<= ICSK_CA_PRIV_SIZE`（104 bytes）完整內嵌。
   - 支援 `/sys/module/tcp_bbr3/parameters/` 執行期調參、Loss / ECN CE 分流折扣與每輪（per-round）`inflight_hi` 節流。
   - 開機預設維持 `cubic + fq_codel`，交由 `NezhaTuner` 在遊戲／中華電信場景動態切換至 `bbr3 + fq` 或 `bbr3 + cake`。

3. **可選功能開關（預設關閉，穩健驗證後單獨開啟）**
   - `adios_enable`：ADIOS I/O 排程器（自動偵測分支是否支援）。
   - `lz4_zstd_enable`：`cctv18` 6.12 版 LZ4 1.10.0（ARMv8 ASM）+ ZSTD 1.5.7 補丁。

4. **四層防死機保護網**
   - **第 1 層**：Pre-Flight `.config` 紅線檢查 + `Image` 大小/格式 + `vmlinux.symvers`（`vendor_data_pad` CRC）驗證。
   - **第 2 層**：CI **QEMU ARM64** 實機開機冒煙測試（驗證 `NEZHA_QEMU_BOOT_OK`、`cubic/bbr/westwood`、啟用時實測 `bbr3 <-> cubic` sysctl 切換與零 Panic/Oops）。
   - **第 3 層**：AnyKernel3 鎖死 `nezha` + 嚴格 `boot`-only（`split_boot; flash_boot;`，不碰 `init_boot` / `vbmeta` / `ramdisk`），刷前強制備份當前 `boot` 分區至 `/data/adb/nezha_backups/` 與 `/sdcard/Download/nezha_backups/`（保留最新 3 份）。
   - **第 4 層**：`NezhaTuner v2.2.0` 開機循環熔斷看門狗（連續 2 次開機未撐過 60 秒自動停用並釋放 MCA 投票）。

5. **NezhaTuner v2.2.0 配套調教模組（獨立安裝）**
   - 獨立產出 `NezhaTuner-SM8850-KSU.zip`，相容任何 `init_boot` Root（KernelSU LKM / APatch / Magisk）。
   - 整合 FIFO 事件驅動、中華電信 4G/5G CGNAT/464XLAT 優化（僅對活躍上網介面套用 `tc qdisc` 與 RPS，不動 IMS）、台灣常用 App 與遊戲分級（含《全明星街球派對》`com.longe.allstarhmt`）、遊戲讀圖加速（動態 `read_ahead_kb`、`rq_affinity=2`、`vfs_cache_pressure` 與溫控連動 UFS `auto_hibern8`）、300 Hz 觸控／濕手／防誤觸（`nezha_touchctl`）、TCL M10 `mi_disp` HBM/CABC/DC（附遲滯溫控保護）、大師變焦環 `focus_ring_bridge` 映射與小米 Surge MCA 真硬體 0 mA 旁路供電／充電上限保護。
   - 內建暗色深藍／炭灰 **KernelSU WebUI**（`module/nezha-tuner/webroot/`），即時顯示作用網卡、實際演算法（`bbr3` / `bbr`）、電池電流與 `pstore` 體檢資訊。

---

## 安裝方式

1. **刷入核心**（擇一）：
   - 建議：下載 Release 內未封裝的原始 `Image`，於電腦端以 `magiskboot` 重打包進對應版本的原廠 `boot.img` 後刷入。
   - 或使用原版 Kernel Flasher / Horizon Kernel Flasher 刷入 `AnyKernel3-*.zip`（僅替換 `boot` 分區）。
2. **安裝調教模組**：
   - 於 Root 管理器內獨立安裝 **`NezhaTuner-SM8850-KSU.zip`**，重開機後自動啟用；可於管理器點擊 WebUI 調整各項開關或點擊 Action 循環切換模式。

## 開發與本地檢查

```bash
shellcheck -x -S warning scripts/*.sh
shellcheck -S warning module/nezha-tuner/*.sh
node --check module/nezha-tuner/webroot/app.js
```
