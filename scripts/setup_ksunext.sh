#!/usr/bin/env bash
set -euo pipefail

# Integrate official KernelSU-Next (NO SUSFS) into android16-6.12 GKI common tree
# and patch Kbuild out-of-tree (O=out) KSU_KERNEL_DIR resolution bug.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

WORKDIR="${1:?Usage: $0 <workspace_dir> [ksunext_ref]}"
KSUNEXT_REF="${2:-$KSUNEXT_DEFAULT_REF}"

COMMON_DIR="$WORKDIR/common"
KSUN_DIR="$WORKDIR/KernelSU-Next"
DRIVER_DIR="$COMMON_DIR/drivers"

if [[ ! -d "$DRIVER_DIR" ]]; then
  echo "[ERROR] Kernel drivers directory not found: $DRIVER_DIR" >&2
  exit 1
fi

echo "[+] Setting up KernelSU-Next (ref: $KSUNEXT_REF, NO SUSFS)..."
rm -rf "$KSUN_DIR"
git clone "$KSUNEXT_REPO" "$KSUN_DIR"

pushd "$KSUN_DIR" >/dev/null
if [[ "$KSUNEXT_REF" == "latest" ]]; then
  TARGET_REF="$(git describe --tags --abbrev=0)"
else
  TARGET_REF="$KSUNEXT_REF"
fi
git checkout "$TARGET_REF"

KSU_COMMIT_COUNT="$(git rev-list --count HEAD)"
KSU_VERSION="$((30000 + KSU_COMMIT_COUNT))"
KSU_TAG="$(git describe --tags --abbrev=0 2>/dev/null || echo "$TARGET_REF")"
KSU_SHA="$(git rev-parse --short HEAD)"
popd >/dev/null

echo "[+] KernelSU-Next checked out: tag=$KSU_TAG sha=$KSU_SHA version=$KSU_VERSION"

# Patch Kbuild: fix O=out relative $(srctree)/$(src) -> ../../drivers/kernelsu bug on Linux 6.12
KBUILD_FILE="$KSUN_DIR/kernel/Kbuild"
if grep -q 'KSU_KERNEL_DIR := \$(srctree)/\$(src)' "$KBUILD_FILE"; then
  echo "[+] Patching KernelSU-Next Kbuild for O=out include path resolution..."
  sed -i 's|KSU_KERNEL_DIR := \$(srctree)/\$(src)|KSU_KERNEL_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))|' "$KBUILD_FILE"
fi

# Verify patched line
grep -n 'KSU_KERNEL_DIR' "$KBUILD_FILE"

# Wire drivers/kernelsu symlink, Makefile, and Kconfig
ln -sfn "$(realpath --relative-to="$DRIVER_DIR" "$KSUN_DIR/kernel")" "$DRIVER_DIR/kernelsu"

if ! grep -q 'kernelsu' "$DRIVER_DIR/Makefile"; then
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$DRIVER_DIR/Makefile"
fi

if ! grep -q 'drivers/kernelsu/Kconfig' "$DRIVER_DIR/Kconfig"; then
  sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' "$DRIVER_DIR/Kconfig"
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KSU_VERSION=$KSU_VERSION" >> "$GITHUB_ENV"
  echo "KSU_TAG=$KSU_TAG" >> "$GITHUB_ENV"
  echo "KSU_SHA=$KSU_SHA" >> "$GITHUB_ENV"
fi
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "ksu_version=$KSU_VERSION" >> "$GITHUB_OUTPUT"
  echo "ksu_tag=$KSU_TAG" >> "$GITHUB_OUTPUT"
fi

echo "[+] KernelSU-Next integration complete (SUSFS NOT included)."
