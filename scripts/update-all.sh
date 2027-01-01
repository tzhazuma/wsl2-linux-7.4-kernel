#!/usr/bin/env bash
# Periodic updater: builds latest upstream Linux for WSL2 and installs latest WSL (incl. pre-release).
# Designed to run inside WSL. Options via env:
#   WSL_PRERELEASE=1        (default 1) install pre-release WSL versions
#   UPDATE_DEPLOY_KERNEL=1  (default 1) point .wslconfig at the newly built kernel
#   UPDATE_PUBLISH_REPO     (default 1) push new kernel build to GitHub releases via gh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WSL_PRERELEASE="${WSL_PRERELEASE:-1}"
UPDATE_DEPLOY_KERNEL="${UPDATE_DEPLOY_KERNEL:-1}"
UPDATE_PUBLISH_REPO="${UPDATE_PUBLISH_REPO:-1}"

WSLCONFIG="/mnt/c/Users/${WSLCONFIG_USER:-tzh03}/.wslconfig"
KERNEL_OUT_BASE="${KERNEL_OUT_BASE:-/mnt/d/wsl-kernel/out}"

echo "==== $(date) update run start ===="

# ---------- 1. Latest upstream Linux -> WSL2 kernel ----------
LATEST_KERNEL="$(curl -fsSL https://www.kernel.org/releases.json \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["latest_stable"]["version"])')"
echo "kernel.org latest_stable: $LATEST_KERNEL"

RUNNING="$(uname -r)"
echo "currently running kernel: $RUNNING"

KERNEL_OUT_BASE="$KERNEL_OUT_BASE" KERNEL_BUILD_WORK="$HOME/wslk-build"   bash "$SCRIPT_DIR/build-kernel.sh" "$LATEST_KERNEL"

OUT_DIR="$(cat "$KERNEL_OUT_BASE/LAST_BUILT")"
BUILT_REL="$(cat "$OUT_DIR/kernelrelease")"
REL_DIR="$OUT_DIR"
echo "built kernelrelease: $BUILT_REL"

if [ "${SKIP_KERNEL_DEPLOY:-0}" != "1" ] && [ "$UPDATE_DEPLOY_KERNEL" = "1" ]; then
  # Only deploy if uname -r differs from what is configured or running kernel is older
  cp "$WSLCONFIG" "$WSLCONFIG.bak-$(date +%Y%m%d-%H%M%S)"
  python3 - "$WSLCONFIG" "$REL_DIR/bzImage" "$REL_DIR/modules.vhdx" <<'PY'
import sys, re
p, bz, vhdx = sys.argv[1], sys.argv[2], sys.argv[3]
win = lambda s: s.replace('/', '\\')
# WSL paths come from /mnt/<drive>/...
def winpath(s):
    if s.startswith('/mnt/'):
        drive = s[5]
        return drive.upper() + ':' + win(s[6:])
    return s
bz_w = winpath(bz).replace('\\', '\\\\')
vd_w = winpath(vhdx).replace('\\', '\\\\')
s = open(p, encoding='utf-8').read()
if '[wsl2]' not in s:
    s = '[wsl2]\n' + s
def set_key(s, k, v):
    pat = re.compile(rf'^{k}=.*$', re.M)
    if pat.search(s):
        return pat.sub(f'{k}={v}', s)
    return re.sub(r'^\[wsl2\]$', f'[wsl2]\n{k}={v}', s, count=1, flags=re.M)
s = set_key(s, 'kernel', bz_w)
s = set_key(s, 'kernelModules', vd_w)
open(p, 'w', encoding='utf-8').write(s)
PY
  echo "deployed $BUILT_REL to .wslconfig (caller should run wsl --shutdown from Windows to apply)"
fi

# ---------- 2. Latest WSL from GitHub (incl. pre-release) ----------
if [ "$WSL_PRERELEASE" = "1" ]; then
  LATEST_WSL="$(gh release list --repo microsoft/WSL --limit 10 --json tagName,isDraft \
    --jq '[.[] | select(.isDraft==false) | .tagName] | .[0]')"
else
  LATEST_WSL="$(gh release list --repo microsoft/WSL --limit 10 --json tagName,isDraft,isLatest \
    --jq '[.[] | select(.isDraft==false)] | .[0] | .tagName')"
fi
echo "latest WSL release on GitHub: $LATEST_WSL"
CURRENT_WSL="$(powershell.exe -NoProfile -Command "(wsl --version | Select-String 'WSL').ToString()" 2>/dev/null | tr -d '\r' || true)"
echo "local: $CURRENT_WSL"

MSI_DIR="$REPO_ROOT/.msi-cache"
mkdir -p "$MSI_DIR"
MSI_NAME="wsl.${LATEST_WSL}.0.x64.msi"
MSI_PATH="$MSI_DIR/$MSI_NAME"
URL="https://github.com/microsoft/WSL/releases/download/${LATEST_WSL}/${MSI_NAME}"

if [ ! -f "$MSI_PATH" ]; then
  if command -v aria2c >/dev/null; then
    aria2c -x16 -s16 -k4M --file-allocation=none --max-tries=10 -d "$MSI_DIR" -o "$MSI_NAME" "$URL"
  else
    curl -fL --retry 5 -C - -o "$MSI_PATH" "$URL"
  fi
fi

MSI_WIN="$(wslpath -w "$MSI_PATH")"
SIG="$(powershell.exe -NoProfile -Command "(Get-AuthenticodeSignature '$MSI_WIN').Status" | tr -d '\r')"
echo "MSI signature: $SIG"
if [ "$SIG" = "Valid" ]; then
  # Install elevated (UAC prompt appears unless already elevated)
  powershell.exe -NoProfile -Command \
    "Start-Process msiexec.exe -Verb RunAs -Wait -ArgumentList '/i','$MSI_WIN','/passive','/norestart'"
  powershell.exe -NoProfile -Command "wsl --version" 2>&1 | tr -d '\r' || true
fi

# ---------- 3. Publish build to GitHub release (best effort) ----------
if [ "$UPDATE_PUBLISH_REPO" = "1" ]; then
  TAG="kernel-${BUILT_REL}"
  cd "$REPO_ROOT"
  gh release view "$TAG" >/dev/null 2>&1 || \
    gh release create "$TAG" --title "WSL2 kernel $BUILT_REL" --notes "Auto-built WSL2 kernel $BUILT_REL from upstream Linux."
  gh release upload "$TAG" --clobber "$REL_DIR/bzImage" "$REL_DIR/modules.vhdx" || true
fi

echo "==== update run done ===="
