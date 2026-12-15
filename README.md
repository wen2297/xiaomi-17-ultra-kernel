# Xiaomi 17 Ultra (`nezha`) Custom Kernel v2.0 — Dual KMI + BBRv3 + 4-Layer Anti-Brick + NezhaTuner WebUI

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5）** 的 `android16-6.12` GKI + 官方 **`MiCode nezha-w-oss` 七大倉庫校準** 雙版本內核自動編譯專案。

同時提供 **1. 官方澎湃 HyperOS 版** 與 **2. 類原生 AOSP / LineageOS 版**，均整合 **官方 KernelSU（`tiann/KernelSU v3.3.1`，不含 SUSFS）**、**KMI-Safe BBRv3 (`tcp_bbr3`)**、**四層防死機保護網** 與 **NezhaTuner v2.0.0**（事件驅動 + KernelSU WebUI 暗色開關面板）。

---

## 核心升級亮點 (v2.0)

1. **官方 `nezha-w-oss` 七倉元資料同步與實證校準**（`scripts/sync_micode_ref.sh`）
   - 追蹤 `Xiaomi_Kernel_OpenSource`、`kernel_devicetree`、`vendor_xiaomi_proprietary_touch-driver`、`vendor_opensource_display-drivers`、`vendor_qcom_opensource_display-devicetree`、`vendor_qcom_opensource_camera-kernel`、`vendor_qcom_opensource_wlan` 最新 Commit SHA。
   - `nezha_touchctl.c` 嚴格對齊 `nezha-w-oss` 的 `xiaomi_touch_type_common.h`（修正 `RESET_MODE=6`）與 Synaptics TCM 驅動 `syna_xiaomi_driver.c`（300 Hz 採樣率 `DATA_MODE_1013`、濕手/薄手套 `DATA_MODE_1094`、邊緣防誤觸 `DATA_MODE_7`）。
2. **雙 KMI 世代自動對應 & 精簡安全紅線**
   - `android16-6.12-2025-06` (`6.12.23`) → `android16-5`（產物標註 `KMI5-HyperOS3`）
   - `android16-6.12-2026-03` (`6.12.69`) / `android16-6.12-2026-12` (`6.12.97`) → `android16-6`（產物標註 `KMI6-HyperOS4`）
   - 移除 `-fno-stack-protector` 與全域 `-Wno-error`；完整含 `CVE-2026-43499` + `CVE-2026-53166` (`74e144274af3`) 修補；HyperOS 預設關閉 Re-Kernel（保留手動開關給 NoActive 用戶）；Baseband-guard 改為固定 Commit SHA 且預設關閉；嚴禁強開 `CONFIG_ZRAM=y`、透明代理（`IP_SET`/`IP6_NF_NAT`）、Droidspaces 與 KPM。
3. **KMI-Safe BBRv3 + Oryon 微架構優化 + AutoFDO + QPaCE 實驗開關**
   - `patches/common/0003-tcp-bbrv3-6.12.patch` 獨立註冊 `tcp_bbr3`，零修改 `struct tcp_sock` / `struct rate_sample` / `struct inet_connection_sock` 欄位偏移，與 `bbr` / `cubic` / `westwood` 並存。
   - 編譯加入 `-mcpu=oryon-1 -mno-outline`（相容退回 `-mtune=oryon-1`）與樹內官方 `gki/aarch64/afdo/kernel.afdo` 疊加 `ThinLTO`。
   - 提供預設關閉之 `qpace_exp` 實驗開關（對應 `nezha-w-oss` 設備樹 `qcom,qpace`）。
4. **四層防死機保護網**
   - **第 1 層**：Image 二進位/大小檢查（15–80 MB）+ `.config` 安全紅線 + `Module.symvers` / `stgdiff` KMI 閘門。
   - **第 2 層**：CI **QEMU ARM64** 實機開機冒煙測試（真 ARM64 BusyBox，驗證 `NEZHA_QEMU_BOOT_OK`、`bbr3` 與零 Panic/Oops）。
   - **第 3 層**：AnyKernel3 鎖死 `nezha` + `boot`-only，寫入前強制備份當前槽位 `boot` 至 `/data/adb/nezha_backups/` 與 `/sdcard/Download/nezha_backups/`（保留最新 3 份，失敗即中止）。
   - **第 4 層**：`NezhaTuner v2.0` 開機循環熔斷看門狗（連續 2 次開機未撐過 60 秒自動建立 `disable`）。
5. **NezhaTuner v2.0.0（事件驅動 + KernelSU WebUI 開關面板）**
   - 以 `logcat -b events -T 1 -v brief -s wm_set_resumed_activity screen_toggled` 取代 `dumpsys` 輪詢並根除 AOD 誤判。
   - 交還亮屏 `top-app`/`walt`/`core_ctl` 給高通 Perf HAL / ADPF / LTPO；遊戲分輕中載與重度 3D 核數分流並於 >41.5 °C 平滑降檔；絕不干預 `mi_thermald` 與 `PowerKeeper`。
   - 內建暗色深藍／炭灰質感 **KernelSU WebUI**（`module/nezha-tuner/webroot/`），一鍵控制模式／救援檔、300 Hz 觸控／濕手／邊緣防誤觸、TCL M10 `mi_disp` HBM（附 >42 °C 保護）／CABC／DC 調光、大師變焦環全域映射與充電上限／旁路供電。
