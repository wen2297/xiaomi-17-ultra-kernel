# Xiaomi 17 Ultra (`nezha`) Custom Kernel — Pure No-KSU `cctv18` 6.12 GKI

適用於 **小米 17 Ultra（`nezha` / SM8850 / 驍龍 8 Elite Gen 5）** 的 `android16-6.12` GKI（HyperOS 4 / `6.12.69+`、HyperOS 3 / `6.12.23+`）自動化純淨核心編譯倉庫。

採 **No-KSU（Pure Boot）** 極簡架構：不內建 KernelSU、保留裝置 `init_boot` 既有 Root（KernelSU LKM / APatch / Magisk），亦不包含獨立使用者空間模組——統一由 **`NezhaControl` ROM** 端接管控制。

---

## 核心特色

1. **極簡 `cctv18` `android16-6.12` GKI 管線**
   - 來源：`cctv18/android_gki_kernel_common`（預設 `android16-6.12-2026-03` = `6.12.69+` / `KMI6-HyperOS4`；備選 `android16-6.12-2025-06` = `6.12.23+` / `KMI5-HyperOS3`）。
   - 嚴格維持 **`LTO_NONE` + `GENDWARFKSYMS --stable` + `DWARF5` + `RFKILL=m` + `ZRAM=m`**，並驗證 **`CONFIG_EROFS_FS=y`、`CONFIG_EROFS_FS_ZIP=y`、`CONFIG_LZ4_DECOMPRESS=y`**，確保與原廠 `vendor_dlkm` / `system_dlkm` 的 symbol CRC 完全相符。
   - KMI-Safe 精簡：`CC_OPTIMIZE_FOR_PERFORMANCE`（`-O2`）、`CPU_IDLE_GOV_TEO=y`、`WQ_WATCHDOG=n`、`PID_IN_CONTEXTIDR=n`、`WQ_POWER_EFFICIENT_DEFAULT=y`、`CRYPTO_AES_ARM64_CE_CCM=y`、`BLK_WBT_MQ=y`、`EROFS_FS_PCPU_KTHREAD=y`（含 `HIPRI`），並於上游已開 THP / RCU Lazy 時強制 `TRANSPARENT_HUGEPAGE_MADVISE=y` 與 `RCU_LAZY_DEFAULT_OFF=n`（搭配上游 `CONFIG_RCU_NOCB_CPU_DEFAULT_ALL=y`）；保留 `SOFTLOCKUP_DETECTOR=y`、`KASAN_HW_TAGS=y`、`KFENCE=y`、`HZ_250=y`、`CONFIG_LRU_GEN_ENABLED=y` 與 `CONFIG_DEFAULT_FQ=y`。
   - 原生內建：`bbr3`（啟用時預設）/ `bbr` / `cubic` / `westwood` + `fq`（預設）/ `fq_codel` / `cake` + `MGLRU`。
   - 必要補丁：小米 SM8850 DRM clone validation bypass、舊版 `6.12.23` DMV debug hooks、**台灣中華電信 4G/5G TCP 開機預設**（[0002-tcp-cht-tw-mobile-defaults.patch](patches/net/0002-tcp-cht-tw-mobile-defaults.patch)：`mtu_probing=1`、`keepalive=240/30/4`、`slow_start_after_idle=0`、`ecn=2`、`fastopen=3`），以及 **5G / Wi-Fi 6E/7 高頻寬緩衝區與收包佇列優化**（[0003-net-high-bdp-wifi-5g-buffers.patch](patches/net/0003-net-high-bdp-wifi-5g-buffers.patch)：`rmem_max`/`tcp_rmem` 上限 16 MB、`wmem_max`/`tcp_wmem` 上限 8 MB、`netdev_max_backlog=4096`、`netdev_budget=600`，零 ABI 變動且保留執行期 `sysctl` 調整；嚴格 `-F 0` 套用）。

2. **獨立零 ABI 侵入 KMI-Safe BBRv3（`tcp_bbr3`）與功能開關**
   - `bbrv3_enable`（預設 **`true`**）：僅新增 [tcp_bbr3.c](patches/net/tcp_bbr3.c) 並註冊至 `net/ipv4/Kconfig`、`net/ipv4/Makefile`，不改動核心網路結構體或匯出符號；對齊 IETF/Google BBRv3 5s/10s 雙視窗 `PROBE_RTT`、交叉相乘精確掉包/ECN 門檻、Loss/ECN 分流折扣與 per-round `inflight_hi` 節流。啟用時開機預設為 `bbr3 + fq`（關閉時退回原生 `bbr + fq`）。
   - `adios_enable`（預設 **`true`**）：ADIOS I/O 排程器（自動偵測分支支援並於 QEMU 驗證註冊）。
   - `lz4_zstd_enable`（預設 **`false`**，**實驗開關**）：`cctv18` 6.12 版 LZ4 1.10.0（ARMv8 ASM）+ ZSTD 1.5.7 補丁；因會變動 `LZ4_*`/`zstd_*` 符號 DWARF CRC，開啟時自動打包為 `-EXP.zip` 並隔離發佈為 GitHub **Pre-release**。

3. **供應鏈 SHA256 鎖定與智慧動態 `ccache`＋三層防死機保護網**
   - **全二進位 SHA256 校驗**：Clang 19、Rust、build-tools、`bindgen-cli`、`ccache-ECS` 與 Magisk 工具全數鎖定 SHA256；`common.zip` 鎖定完整 40 碼上游 commit SHA，`ccache` key 結合上游 SHA 與編譯相關本地雜湊（同版重跑零上傳、改 Release 文案不誤失效）。
   - **第 1 層**：Pre-Flight `.config` 紅線檢查（含 `=[ym]` 雙向攔截禁用項、`HZ_250=y`、`DEFAULT_BBR3=y`/`DEFAULT_BBR=y`、`DEFAULT_FQ=y`、`LRU_GEN_ENABLED=y`、條件式 `THP_MADVISE=y` / `RCU_LAZY` 與 `EROFS_FS_ZIP` + `LZ4_DECOMPRESS`）+ `Image` 大小/格式 + `vmlinux.symvers`（`vendor_data_pad` CRC 與選用 `configs/kmi_expected_crc.txt`，見 [kmi_expected_crc.txt.example](configs/kmi_expected_crc.txt.example)）驗證。
   - **第 2 層**：CI **QEMU ARM64** 免 `sudo` 實機開機冒煙測試（驗證 `NEZHA_QEMU_BOOT_OK`、`default_qdisc=fq`、中華電信 TCP 預設與 5G/Wi-Fi 16MB/8MB 緩衝區＋4096 backlog、MGLRU 非零、`enable_rcu_lazy=Y`、`cubic/bbr/westwood`、啟用時實測 `bbr3` 預設、`bbr3 <-> bbr` 切換與 `bbr3_beta` 讀寫、`adios` 排程器註冊及零 Panic/Oops）。
   - **第 3 層**：AnyKernel3 鎖死 `nezha` + `kmi_gen.txt` KMI5/KMI6 世代防呆 + 嚴格 `boot`-only（`split_boot; flash_boot;`，不碰 `init_boot` / `vbmeta` / `ramdisk`），刷前以 `bs=1048576` 高速備份當前 `boot` 分區並永久保留 `boot_known_good.img` 至 `/data/adb/nezha_backups/` 與 `/sdcard/Download/nezha_backups/`（時間戳備份保留最新 3 份）。

---

## 刷入方式

- **推薦**：下載 Release 內未封裝的原始 `Image`，於電腦端以 `magiskboot` 重打包進對應版本的原廠 `boot.img` 後刷入。
- **備選**：使用原版 Kernel Flasher 刷入 `AnyKernel3-*.zip`（僅替換 `boot` 分區，保留 `init_boot` 既有 Root）。

## 本地檢查

```bash
shellcheck -x -S warning scripts/*.sh
bash -n scripts/*.sh
sh -n anykernel3/anykernel.sh
```
