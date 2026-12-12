#!/usr/bin/env bash
set -euo pipefail

# Verify compiled kernel Image/.config for the target variant (hyperos or aosp)
# and package a boot-only AnyKernel3 zip with ARM64-v8a binaries.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

WORKDIR="${1:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
OUT_DIR="${2:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
DIST_DIR="${3:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"

KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
  VARIANT_TAG="AOSP"
  VARIANT_TITLE="AOSP / LineageOS Custom ROM"
else
  VARIANT_TAG="HyperOS"
  VARIANT_TITLE="Official HyperOS 4"
fi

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

echo "[+] Verifying kernel Image & .config (variant: $KERNEL_VARIANT / $VARIANT_TITLE)..."
KERNEL_BANNER="$(strings -a "$IMAGE" | grep -m 1 '^Linux version ' || true)"
if [[ -z "$KERNEL_BANNER" ]]; then
  echo "[ERROR] Could not locate Linux version banner in $IMAGE" >&2
  exit 1
fi
echo "    Banner: $KERNEL_BANNER"

KERNEL_RELEASE="$(awk '{print $3}' <<<"$KERNEL_BANNER")"
echo "    Release: $KERNEL_RELEASE"

# Common mandatory config assertions
for cfg in \
  CONFIG_KSU=y \
  CONFIG_RFKILL=y \
  CONFIG_NET_SCH_FQ=y \
  CONFIG_NET_SCH_FQ_CODEL=y \
  CONFIG_NET_SCH_CAKE=y \
  CONFIG_LRU_GEN_ENABLED=y \
  CONFIG_PM_WAKELOCKS_GC=y \
  CONFIG_NTFS3_FS=y; do
  grep -Fxq "$cfg" "$DOT_CONFIG" || { echo "[ERROR] $cfg missing in .config!" >&2; exit 1; }
done

# Variant-specific assertions
if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
  for acfg in CONFIG_NTSYNC=y CONFIG_PID_NS=y CONFIG_USER_NS=y CONFIG_POSIX_MQUEUE=y CONFIG_DEVTMPFS=y; do
    grep -Fxq "$acfg" "$DOT_CONFIG" || { echo "[ERROR] AOSP option $acfg missing in .config!" >&2; exit 1; }
  done
  if grep -Fxq 'CONFIG_REKERNEL=y' "$DOT_CONFIG"; then
    echo "[ERROR] CONFIG_REKERNEL=y should be disabled on AOSP variant!" >&2
    exit 1
  fi
else
  if [[ "${REKERNEL_ENABLE:-true}" == "true" ]]; then
    grep -Fxq 'CONFIG_REKERNEL=y' "$DOT_CONFIG" || { echo "[ERROR] CONFIG_REKERNEL=y missing on HyperOS variant!" >&2; exit 1; }
  fi
fi

# Strictly verify SUSFS is NOT enabled
if grep -q '^CONFIG_KSU_SUSFS=y' "$DOT_CONFIG"; then
  echo "[ERROR] CONFIG_KSU_SUSFS=y was unexpectedly enabled!" >&2
  exit 1
fi

echo "[+] Kernel verification passed for ${VARIANT_TITLE} (Official KernelSU, NO SUSFS)."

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

file "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" | grep -q 'ARM aarch64' || {
  echo "[ERROR] AnyKernel3 tools are not ARM aarch64!" >&2
  file "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" >&2
  exit 1
}

# Install Image, variant-stamped anykernel.sh, optional tuner module, and build metadata
cp -f "$IMAGE" "$AK3_DIR/Image"
sed "s|__VARIANT_TITLE__|${VARIANT_TITLE}|g" "$REPO_ROOT/anykernel3/anykernel.sh" > "$AK3_DIR/anykernel.sh"
if [[ -f "$DIST_DIR/NezhaTuner-SM8850-KSU.zip" ]]; then
  cp -f "$DIST_DIR/NezhaTuner-SM8850-KSU.zip" "$AK3_DIR/nezha_tuner.zip"
fi

BUILD_TIME="$(TZ='Asia/Taipei' date +'%Y-%m-%d %H:%M:%S %Z')"
KSU_TAG_STR="${KSU_TAG:-unknown}"
KSU_VER_STR="${KSU_VERSION:-unknown}"

cat > "$AK3_DIR/BUILD_INFO.txt" <<EOF
Device: Xiaomi 17 Ultra (nezha) / SM8850
Edition: ${VARIANT_TITLE} (${VARIANT_TAG})
Kernel Release: $KERNEL_RELEASE
Kernel Banner: $KERNEL_BANNER
Base Branch: ${KERNEL_BRANCH:-android16-6.12-2026-03}
MiCode Reference: MiCode/Xiaomi_Kernel_OpenSource (popsicle-w-oss @ ${MICODE_COMMIT:-unknown})
Root Solution: Official KernelSU (tiann/KernelSU) ${KSU_TAG_STR} (version ${KSU_VER_STR}, NO SUSFS)
Variant Highlights:
  - Freezing Strategy: $( [[ "$KERNEL_VARIANT" == "aosp" ]] && echo "Pure AOSP cgroup v2 Cached App Freezer (Re-Kernel disabled for zero Binder hook overhead)" || echo "Re-Kernel + Netlink (${REKERNEL_ENABLE:-true}) for HyperOS Millet/Freezer/NoActive" )
  - AOSP / Linux Extensions: $( [[ "$KERNEL_VARIANT" == "aosp" ]] && echo "NTSync (/dev/ntsync), PID/IPC/USER Namespaces, POSIX MQueue, devtmpfs, HCI VHCI" || echo "Standard HyperOS GKI KMI profile" )
Common Features:
  - ADIOS I/O Scheduler: ${ADIOS_ENABLE:-true}
  - LZ4 1.10.0 + ZSTD 1.5.7 + NTFS3 Read/Write: enabled
  - Wakelock GC + MGLRU + TEO cpuidle + Baseband-guard: enabled
  - Advanced Netfilter/IPSet/IPv6 NAT + fq_codel/fq/cake: enabled
  - Adaptive 4-Tier Tuner v1.3.0 (Wi-Fi Stability + CHT 4G LTE + TW Apps + HyperOS/AOSP Auto-Detect): bundled
  - SUSFS: disabled (explicitly excluded)
Build Time: $BUILD_TIME
EOF

if [[ -f "$WORKDIR/micode-popsicle-w-oss-manifest.txt" ]]; then
  cp -f "$WORKDIR/micode-popsicle-w-oss-manifest.txt" "$AK3_DIR/MICODE_REF.txt"
fi

mkdir -p "$DIST_DIR"
ZIP_NAME="AnyKernel3-Xiaomi17Ultra-nezha-${VARIANT_TAG}-${KERNEL_RELEASE}-KSU-${KSU_TAG_STR}.zip"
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

cp -f "$DOT_CONFIG" "$DIST_DIR/kernel-${KERNEL_VARIANT}.config"
cp -f "$AK3_DIR/BUILD_INFO.txt" "$DIST_DIR/BUILD_INFO-${KERNEL_VARIANT}.txt"

pushd "$DIST_DIR" >/dev/null
sha256sum "$ZIP_NAME" "BUILD_INFO-${KERNEL_VARIANT}.txt" > "SHA256SUMS-${KERNEL_VARIANT}"
popd >/dev/null

echo "[+] Packaged ${VARIANT_TITLE} AnyKernel3 zip: $ZIP_PATH"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS-${KERNEL_VARIANT}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "zip_name=$ZIP_NAME" >> "$GITHUB_OUTPUT"
  echo "kernel_release=$KERNEL_RELEASE" >> "$GITHUB_OUTPUT"
  echo "variant_tag=$VARIANT_TAG" >> "$GITHUB_OUTPUT"
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "ZIP_NAME=$ZIP_NAME" >> "$GITHUB_ENV"
  echo "KERNEL_RELEASE=$KERNEL_RELEASE" >> "$GITHUB_ENV"
fi
