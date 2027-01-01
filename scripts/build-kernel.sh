#!/usr/bin/env bash
# Build a WSL2 kernel from upstream Linux + Microsoft's WSL2 config, dxgkrnl and private patches.
# Usage: build-kernel.sh [version|latest]   (default: 7.4)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PATCH_FILE="$REPO_ROOT/patches/ms-wsl2-extras.patch"

VERSION="${1:-7.4}"
if [ "$VERSION" = "latest" ]; then
  VERSION="$(curl -fsSL https://www.kernel.org/releases.json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["latest_stable"]["version"])')"
fi
# Major.minor (for kernel.org vX.x dir lookup)
MAJMIN="${VERSION%.*}"
[ "$MAJMIN" = "$VERSION" ] && MAJMIN="$VERSION"

WORK="${KERNEL_BUILD_WORK:-$HOME/wslk-build}"
SRC="$WORK/linux-$VERSION"
MS_CACHE="$WORK/ms-kernel"
OUT_BASE="${KERNEL_OUT_BASE:-$REPO_ROOT/out}"

mkdir -p "$WORK" "$OUT_BASE"
cd "$WORK"

echo "== target kernel: $VERSION =="
if [ ! -d "$SRC" ]; then
  if [ ! -f "linux-$VERSION.tar.xz" ]; then
    curl -fsSL --retry 3 -o "linux-$VERSION.tar.xz" \
      "https://cdn.kernel.org/pub/linux/kernel/v${MAJMIN%.*}.x/linux-$VERSION.tar.xz"
  fi
  tar xf "linux-$VERSION.tar.xz"
fi

# Microsoft WSL2 kernel tree: config + dxgkrnl driver + uapi header + packaging script
if [ ! -d "$MS_CACHE/.git" ]; then
  git clone --depth 1 -b linux-msft-wsl-6.18.y --filter=blob:none \
    https://github.com/microsoft/WSL2-Linux-Kernel.git "$MS_CACHE"
else
  git -C "$MS_CACHE" fetch --depth 1 origin linux-msft-wsl-6.18.y && \
    git -C "$MS_CACHE" checkout -q FETCH_HEAD || true
fi

cd "$SRC"

# No-root provisioning of libelf headers and qemu-img (only when missing on the system)
DEPS="$WORK/deps"
if [ ! -e /usr/include/gelf.h ]; then
  mkdir -p "$DEPS"
  if [ ! -e "$DEPS/root/usr/include/gelf.h" ]; then
    (cd "$DEPS" && apt-get download libelf-dev >/dev/null 2>&1 && for d in *.deb; do dpkg -x "$d" root; done)
  fi
  ln -sf /usr/lib/x86_64-linux-gnu/libelf.so.1 "$DEPS/root/usr/lib/x86_64-linux-gnu/libelf.so" || true
fi
if [ ! -x /usr/bin/qemu-img ] && [ -z "${QEMU_IMG_SKIP:-}" ]; then
  mkdir -p "$WORK/qemu"
  if [ ! -x "$WORK/qemu/root/usr/bin/qemu-img" ]; then
    (cd "$WORK/qemu" && apt-get download qemu-utils >/dev/null 2>&1 && dpkg -x qemu-utils*.deb root)
  fi
  export PATH="$WORK/qemu/root/usr/bin:$PATH"
fi
export CPATH="$DEPS/root/usr/include${CPATH:+:$CPATH}"
export LIBRARY_PATH="$DEPS/root/usr/lib/x86_64-linux-gnu${LIBRARY_PATH:+:$LIBRARY_PATH}"

# Config from Microsoft
cp "$MS_CACHE/arch/x86/configs/config-wsl" .config

# Port dxgkrnl (new files)
rm -rf drivers/hv/dxgkrnl
cp -r "$MS_CACHE/drivers/hv/dxgkrnl" drivers/hv/dxgkrnl
cp "$MS_CACHE/include/uapi/misc/d3dkmthk.h" include/uapi/misc/d3dkmthk.h
grep -q 'dxgkrnl/Kconfig' drivers/hv/Kconfig || \
  sed -i '0,/^endmenu/s//source "drivers\/hv\/dxgkrnl\/Kconfig"\n\nendmenu/' drivers/hv/Kconfig
grep -q 'CONFIG_DXGKRNL' drivers/hv/Makefile || \
  printf '\nobj-$(CONFIG_DXGKRNL)\t\t+= dxgkrnl/\n' >> drivers/hv/Makefile

# Microsoft's private patches
if [ -f "$PATCH_FILE" ] && [[ "$VERSION" == 7.4* ]]; then
  if patch -p1 --dry-run -f < "$PATCH_FILE" >/dev/null 2>&1; then
    patch -p1 -f < "$PATCH_FILE"
    echo "applied ms-wsl2-extras.patch cleanly"
  else
    echo "WARNING: patch did not apply cleanly; applying with --fuzz=3"
    patch -p1 --fuzz=3 -f -r "$WORK/rejects.rej" < "$PATCH_FILE" || true
  fi
fi

# Enable dxgkrnl, disable debug info (avoids needing pahole and speeds up build)
./scripts/config --file .config \
  -e DXGKRNL \
  -d DEBUG_INFO_BTF -d DEBUG_INFO_BTF_MODULES \
  -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -d DEBUG_INFO_DWARF4 -d DEBUG_INFO_DWARF5 \
  -d DEBUG_INFO_REDUCED -e DEBUG_INFO_NONE
make olddefconfig >/dev/null

REL="$(make -s kernelrelease)"
echo "== building $REL =="
make -j"$(nproc)"

rm -rf "$WORK/modules-$REL" "$WORK/headers-$REL"
make INSTALL_MOD_PATH="$WORK/modules-$REL" INSTALL_MOD_STRIP=1 modules_install
make headers_install INSTALL_HDR_PATH="$WORK/headers-$REL"

PERF_DIR="$WORK/perf-$REL"
rm -rf "$PERF_DIR"
if ! make -C tools/perf NO_JEVENTS=1 NO_JVMTI=1 NO_LIBTRACEEVENT=1 install DESTDIR="$PERF_DIR" prefix=/ >/dev/null 2>&1; then
  mkdir -p "$PERF_DIR/bin"
fi

VHDX="$WORK/modules-$REL.vhdx"
rm -f "$VHDX"
SUDO_USER="$(id -un)" bash "$MS_CACHE/Microsoft/scripts/gen_artifacts_vhdx.sh" \
  "$WORK/modules-$REL" "$WORK/headers-$REL" "$PERF_DIR" "$REL" "$VHDX"

OUT_DIR="$OUT_BASE/$REL"
mkdir -p "$OUT_DIR"
cp arch/x86/boot/bzImage "$OUT_DIR/bzImage"
cp "$VHDX" "$OUT_DIR/modules.vhdx"
echo "$REL" > "$OUT_DIR/kernelrelease"
echo "$OUT_DIR" > "$OUT_BASE/LAST_BUILT"

echo "== done: $OUT_DIR =="
ls -la "$OUT_DIR"
