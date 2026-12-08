#!/usr/bin/env bash
set -euo pipefail

# Verify compiled kernel Image/.config and package a boot-only AnyKernel3 zip
# with ARM64-v8a busybox/magiskboot/magiskpolicy (required for 64-bit-only SM8850).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

WORKDIR="${1:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
OUT_DIR="${2:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
DIST_DIR="${3:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"

IMAGE="$OUT_DIR/arch/arm64/boot/Image"
DOT_CONFIG="$OUT_DIR/.config"

if [[ ! -f "$IMAGE" ]]; then
  echo "[ERROR] Compiled kernel Image not found: $IMAGE" >&2
  exit 1
fi
if [[ ! -f "$DOT_CONFIG" ]]; then
  echo "[ERROR] Compiled .config not found: $DOT_CONFIG" >&2
  exit 1
fi

echo "[+] Verifying kernel Image & .config..."
KERNEL_BANNER="$(strings -a "$IMAGE" | grep -m 1 '^Linux version ' || true)"
if [[ -z "$KERNEL_BANNER" ]]; then
  echo "[ERROR] Could not locate Linux version banner in $IMAGE" >&2
  exit 1
fi
echo "    Banner: $KERNEL_BANNER"

KERNEL_RELEASE="$(awk '{print $3}' <<<"$KERNEL_BANNER")"
echo "    Release: $KERNEL_RELEASE"

# Mandatory config assertions
grep -Fxq 'CONFIG_KSU=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_KSU=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_RFKILL=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_RFKILL=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_NET_SCH_FQ=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_NET_SCH_FQ=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_NET_SCH_FQ_CODEL=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_NET_SCH_FQ_CODEL=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_NET_SCH_CAKE=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_NET_SCH_CAKE=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_LRU_GEN_ENABLED=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_LRU_GEN_ENABLED=y missing in .config!" >&2; exit 1; }
grep -Fxq 'CONFIG_PM_WAKELOCKS_GC=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_PM_WAKELOCKS_GC=y missing in .config!" >&2; exit 1; }

# Strictly verify SUSFS is NOT enabled
if grep -q '^CONFIG_KSU_SUSFS=y' "$DOT_CONFIG"; then
  echo "[ERROR] CONFIG_KSU_SUSFS=y was unexpectedly enabled!" >&2
  exit 1
fi

echo "[+] Kernel verification passed (Official KernelSU + MGLRU + Wakelock GC + FQ/FQ_CODEL/CAKE enabled, SUSFS absent)."

# Optional KPM (KPatch-Next) kernel patching
if [[ "${KPM_ENABLE:-false}" == "true" ]]; then
  echo "[+] Applying KPatch-Next (KPM) to kernel Image..."
  KPM_DIR="$WORKDIR/kpm"
  mkdir -p "$KPM_DIR"
  curl -fsSL -o "$KPM_DIR/kptools-linux" "https://github.com/KernelSU-Next/KPatch-Next/releases/latest/download/kptools-linux"
  curl -fsSL -o "$KPM_DIR/kpimg-linux" "https://github.com/KernelSU-Next/KPatch-Next/releases/latest/download/kpimg-linux"
  chmod +x "$KPM_DIR/kptools-linux"
  "$KPM_DIR/kptools-linux" -p -i "$IMAGE" -k "$KPM_DIR/kpimg-linux" -o "$KPM_DIR/Image.kpm"
  mv -f "$KPM_DIR/Image.kpm" "$IMAGE"
fi

# Fetch pinned AnyKernel3
AK3_DIR="$WORKDIR/AnyKernel3"
rm -rf "$AK3_DIR"
git clone "$ANYKERNEL3_REPO" "$AK3_DIR"
git -C "$AK3_DIR" checkout --quiet "$ANYKERNEL3_REF"
rm -rf "$AK3_DIR/.git" "$AK3_DIR/.github" "$AK3_DIR/README.md"
rm -f "$AK3_DIR"/Image* "$AK3_DIR"/zImage* "$AK3_DIR"/dtb "$AK3_DIR"/*.img

# Extract ARM64-v8a busybox/magiskboot/magiskpolicy from verified Magisk APK
# SM8850 (Snapdragon 8 Elite Gen 5) is ARM64-only; 32-bit tools fail with Exec format error.
MAGISK_DIR="$WORKDIR/magisk_tools"
mkdir -p "$MAGISK_DIR"
MAGISK_APK="$MAGISK_DIR/Magisk-${MAGISK_VERSION}.apk"
echo "[+] Downloading Magisk ${MAGISK_VERSION} for ARM64-v8a AnyKernel3 tools..."
curl -fsSL -o "$MAGISK_APK" "$MAGISK_APK_URL"
printf '%s  %s\n' "$MAGISK_APK_SHA256" "$MAGISK_APK" | sha256sum -c -

unzip -o -q "$MAGISK_APK" \
  'lib/arm64-v8a/libbusybox.so' \
  'lib/arm64-v8a/libmagiskboot.so' \
  'lib/arm64-v8a/libmagiskpolicy.so' \
  -d "$MAGISK_DIR"

cp -f "$MAGISK_DIR/lib/arm64-v8a/libbusybox.so" "$AK3_DIR/tools/busybox"
cp -f "$MAGISK_DIR/lib/arm64-v8a/libmagiskboot.so" "$AK3_DIR/tools/magiskboot"
cp -f "$MAGISK_DIR/lib/arm64-v8a/libmagiskpolicy.so" "$AK3_DIR/tools/magiskpolicy"
chmod 755 "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" "$AK3_DIR/tools/magiskpolicy" "$AK3_DIR/META-INF/com/google/android/update-binary"

# Verify ARM64 ELF
file "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" | grep -q 'ARM aarch64' || {
  echo "[ERROR] AnyKernel3 tools are not ARM aarch64!" >&2
  file "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" >&2
  exit 1
}

# Install Image, custom anykernel.sh, optional tuner module, and build metadata
cp -f "$IMAGE" "$AK3_DIR/Image"
cp -f "$REPO_ROOT/anykernel3/anykernel.sh" "$AK3_DIR/anykernel.sh"
if [[ -f "$DIST_DIR/NezhaTuner-SM8850-KSU.zip" ]]; then
  cp -f "$DIST_DIR/NezhaTuner-SM8850-KSU.zip" "$AK3_DIR/nezha_tuner.zip"
fi

BUILD_TIME="$(TZ='Asia/Taipei' date +'%Y-%m-%d %H:%M:%S %Z')"
KSU_TAG_STR="${KSU_TAG:-unknown}"
KSU_VER_STR="${KSU_VERSION:-unknown}"

cat > "$AK3_DIR/BUILD_INFO.txt" <<EOF
Device: Xiaomi 17 Ultra (nezha) / SM8850 / HyperOS 4
Kernel Release: $KERNEL_RELEASE
Kernel Banner: $KERNEL_BANNER
Base Branch: ${KERNEL_BRANCH:-android16-6.12-2026-03}
MiCode Reference: MiCode/Xiaomi_Kernel_OpenSource (popsicle-w-oss @ ${MICODE_COMMIT:-unknown})
Root Solution: Official KernelSU (tiann/KernelSU) ${KSU_TAG_STR} (version ${KSU_VER_STR}, NO SUSFS)
Features:
  - ADIOS I/O Scheduler: ${ADIOS_ENABLE:-true}
  - Re-Kernel + Netlink: ${REKERNEL_ENABLE:-true}
  - LZ4 1.10.0 + ZSTD 1.5.7: ${LZ4_ZSTD_ENABLE:-true}
  - Baseband-guard (BBG): ${BBG_ENABLE:-true}
  - Wakelock GC + MGLRU + TEO cpuidle: enabled
  - Advanced Netfilter/IPSet/IPv6 NAT: ${BETTER_NET:-true}
  - Queue Disciplines: fq_codel (default), fq (live BBR gaming pacing), cake
  - Default TCP Congestion Control: $( [[ "${BBR_DEFAULT:-false}" == "true" ]] && echo "bbr" || echo "cubic (bbr/brutal available)" )
  - Adaptive 4-Tier Tuner v1.2.1 TW/CHT 4G (Video / TW Eco / Daily / Game): bundled (NezhaTuner-SM8850-KSU.zip)
  - KPM (KPatch-Next): ${KPM_ENABLE:-false}
  - SUSFS: disabled (explicitly excluded)
Build Time: $BUILD_TIME
EOF

if [[ -f "$WORKDIR/micode-popsicle-w-oss-manifest.txt" ]]; then
  cp -f "$WORKDIR/micode-popsicle-w-oss-manifest.txt" "$AK3_DIR/MICODE_REF.txt"
fi

mkdir -p "$DIST_DIR"
ZIP_NAME="AnyKernel3-Xiaomi17Ultra-nezha-${KERNEL_RELEASE}-KSU-${KSU_TAG_STR}.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"

pushd "$AK3_DIR" >/dev/null
zip -r9 -q "$ZIP_PATH" . \
  -x './.git/*' './README.md' './*placeholder' './ramdisk/placeholder' './patch/placeholder'
zip -z "$ZIP_PATH" < BUILD_INFO.txt >/dev/null
popd >/dev/null

# Verify zip integrity and required contents
unzip -t "$ZIP_PATH" >/dev/null
ZIP_LIST="$(unzip -l "$ZIP_PATH")"
for req in 'META-INF/com/google/android/update-binary' 'tools/ak3-core.sh' 'tools/busybox' 'tools/magiskboot' 'anykernel.sh' 'Image'; do
  grep -Fq "$req" <<<"$ZIP_LIST" || { echo "[ERROR] Zip missing $req" >&2; exit 1; }
done

cp -f "$IMAGE" "$DIST_DIR/Image"
cp -f "$DOT_CONFIG" "$DIST_DIR/kernel.config"
cp -f "$AK3_DIR/BUILD_INFO.txt" "$DIST_DIR/BUILD_INFO.txt"

pushd "$DIST_DIR" >/dev/null
if [[ -f "NezhaTuner-SM8850-KSU.zip" ]]; then
  sha256sum "$ZIP_NAME" NezhaTuner-SM8850-KSU.zip Image kernel.config > SHA256SUMS
else
  sha256sum "$ZIP_NAME" Image kernel.config > SHA256SUMS
fi
popd >/dev/null

echo "[+] Packaged AnyKernel3 zip: $ZIP_PATH"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "zip_name=$ZIP_NAME" >> "$GITHUB_OUTPUT"
  echo "kernel_release=$KERNEL_RELEASE" >> "$GITHUB_OUTPUT"
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "ZIP_NAME=$ZIP_NAME" >> "$GITHUB_ENV"
  echo "KERNEL_RELEASE=$KERNEL_RELEASE" >> "$GITHUB_ENV"
fi
