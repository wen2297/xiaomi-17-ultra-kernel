#!/usr/bin/env bash
set -euo pipefail

# Sync MiCode nezha-w-oss reference metadata across all 7 official Xiaomi 17 Ultra
# open-source repositories without cloning full upstream trees into this project.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

WORKDIR="${1:?Usage: $0 <workspace_dir> <manifest_output_file>}"
OUT_MANIFEST="${2:?Usage: $0 <workspace_dir> <manifest_output_file>}"

mkdir -p "$WORKDIR" "$(dirname "$OUT_MANIFEST")"

echo "[+] Querying MiCode ${MICODE_BRANCH} HEAD commits across ${#MICODE_REPOS[@]} official repositories..."

PRIMARY_SHA="unknown"
REPO_SUMMARY=""
for repo in "${MICODE_REPOS[@]}"; do
  sha="$(git ls-remote "https://github.com/${repo}.git" "refs/heads/${MICODE_BRANCH}" 2>/dev/null | awk '{print $1}' | head -n 1 || true)"
  sha="${sha:-unavailable}"
  echo "    - ${repo} (${MICODE_BRANCH}): ${sha}"
  REPO_SUMMARY="${REPO_SUMMARY}${repo}=${sha}"$'\n'
  if [[ "$repo" == "MiCode/Xiaomi_Kernel_OpenSource" ]]; then
    PRIMARY_SHA="$sha"
  fi
done

RAW_BASE="https://raw.githubusercontent.com/MiCode/Xiaomi_Kernel_OpenSource/${MICODE_BRANCH}"
MAKEFILE_RAW="$(curl -fsSL "${RAW_BASE}/Makefile" 2>/dev/null || true)"
MAKEFILE_HEAD="$( [[ -n "$MAKEFILE_RAW" ]] && head -n 6 <<<"$MAKEFILE_RAW" || echo 'N/A' )"
ACK_SHA_CONTENT="$(curl -fsSL "${RAW_BASE}/android/ACK_SHA" 2>/dev/null || echo 'N/A')"
BUILD_CONSTANTS="$(curl -fsSL "${RAW_BASE}/build.config.constants" 2>/dev/null || echo 'N/A')"
NEZHA_CFG="$(curl -fsSL "${RAW_BASE}/build.config.msm.nezha" 2>/dev/null || echo 'N/A')"

{
  echo "=== MiCode Xiaomi 17 Ultra (nezha / SM8850) Official Open-Source Reference Manifest ==="
  echo "Branch: ${MICODE_BRANCH}"
  echo "Synced At: $(TZ='Asia/Taipei' date +'%Y-%m-%d %H:%M:%S %Z')"
  echo ""
  echo "--- 7 Official Repositories (${MICODE_BRANCH}) ---"
  printf '%s' "$REPO_SUMMARY"
  echo ""
  echo "--- Xiaomi_Kernel_OpenSource Makefile (top 6 lines) ---"
  echo "$MAKEFILE_HEAD"
  echo ""
  echo "--- Xiaomi_Kernel_OpenSource build.config.constants ---"
  echo "$BUILD_CONSTANTS"
  echo ""
  echo "--- Xiaomi_Kernel_OpenSource android/ACK_SHA ---"
  echo "$ACK_SHA_CONTENT"
  echo ""
  echo "--- Xiaomi_Kernel_OpenSource build.config.msm.nezha ---"
  echo "$NEZHA_CFG"
} > "$OUT_MANIFEST"

echo "[+] MiCode ${MICODE_BRANCH} reference synced (Xiaomi_Kernel_OpenSource=${PRIMARY_SHA})."
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "MICODE_COMMIT=${PRIMARY_SHA}" >> "$GITHUB_ENV"
  echo "MICODE_BRANCH=${MICODE_BRANCH}" >> "$GITHUB_ENV"
fi
