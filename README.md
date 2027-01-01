# Linux 7.4 WSL2 Kernel (with Microsoft WSL2 patches)

Linux **7.4** custom kernel for WSL2, built from upstream `kernel.org` source plus Microsoft's
private WSL2 kernel changes and `dxgkrnl` GPU driver backported/ported onto it.

Upstream Microsoft WSL2 only tracks the Linux **6.18 LTS** series (`linux-msft-wsl-6.18.y`), so this
project tracks newer upstream kernels for people who want 7.x features in WSL2 without giving up
GPU-P (`/dev/dxg`) or WSL-specific Hyper-V fixes.

## What is included

| Item | Source |
| --- | --- |
| Base | upstream Linux (default `7.4`, or `latest` from kernel.org) |
| Kernel config | `Microsoft/config-wsl` (`arch/x86/configs/config-wsl`) from `microsoft/WSL2-Linux-Kernel` |
| GPU-P driver | `drivers/hv/dxgkrnl` copied from the MS kernel branch + `include/uapi/misc/d3dkmthk.h` + `HV_GPUP_*` GUIDs |
| `swiotlb-pool` | `swiotlb_create_pool()` + `hv_pci_swiotlb=<size>` boot parameter, dedicated DMA32 pool for `hv_pci` devices + sysfs publication (`swiotlb_base`, `swiotlb_size`) |
| `hv-rescind-race` | vmbus sub-channel close/rescind race fixes (`closer_owns`, unbound rescind workqueue, kobject cleanup), plus `netvsc`/`rndis` rescind-safe waits and NAPI lifetime fixes |
| `virtiofs` | `max_pages_limit` bounded by `virtio_max_dma_size()`; note upstream 7.4 already contains the DAX release hang fix (`FUSE_IS_VDAX`) |

Everything is in `patches/ms-wsl2-extras.patch` (verified to apply cleanly to pristine Linux 7.4 with
`patch -p1`), and `scripts/build-kernel.sh` automates the whole build (it pulls `dxgkrnl` and
`d3dkmthk.h` directly from `microsoft/WSL2-Linux-Kernel`).

## Current build

- Kernel release: `7.4.0-microsoft-standard-WSL2`
- Files in GitHub Releases: `bzImage-7.4` (kernel image) and `modules-7.4.vhdx` (modules + headers + `perf`)

### Install

Copy to a fixed location (e.g. `D:\wsl-kernel\out`) and put in `%USERPROFILE%\.wslconfig`:

```ini
[wsl2]
kernel=D:\\wsl-kernel\\out\\bzImage-7.4
kernelModules=D:\\wsl-kernel\\out\\modules-7.4.vhdx
# optional: reserve a dedicated DMA bounce pool for Hyper-V PCI devices (works with WSL >= 3.1.0)
kernelCommandLine=hv_pci_swiotlb=64M
```

Then run `wsl --shutdown` and start WSL again. To revert, remove `kernel` / `kernelModules` /
`kernelCommandLine` and run `wsl --shutdown`.

`hv_pci_swiotlb=64M` is optional: with WSL 3.1.0+ the pool's base/size are published to the host
(`ConfigureGuestDma`) so PCI devices bounce DMA through a reserved region.

## Build from source

Dependencies (Ubuntu/Debian WSL distro): `build-essential flex bison bc libssl-dev rsync mke2fs`
(`e2fsprogs`) and `qemu-img` (`qemu-utils`); `libelf-dev` is needed for `objtool`. `pahole` is not
required because debug info/BTF is disabled by default in `build-kernel.sh`.

```bash
# build default version (7.4)
bash scripts/build-kernel.sh

# build a specific version
bash scripts/build-kernel.sh 7.5

# build the current kernel.org latest_stable
bash scripts/build-kernel.sh latest
```

Output lands in `./out/<kernelrelease>/` (`bzImage`, `modules.vhdx`).

### No-root convenience (this machine)

`build-kernel.sh` runs fine as a normal user without `libelf-dev`/`qemu-img` installed:
it unpacks `libelf-dev` and `qemu-utils` with `apt-get download` + `dpkg -x` into a local prefix and
points `CPATH`/`LIBRARY_PATH` at them, and links against the system's `libelf.so.1`.

## Scheduled updates

`scripts/update-all.sh` is the entry point for the periodic job (cron / scheduled task). It:
1. queries kernel.org `latest_stable`, builds and packages it when the version is newer than the last built one, and deploys it by updating `.wslconfig` (`kernel`, `kernelModules`) + `wsl --shutdown`;
2. checks `microsoft/WSL` GitHub releases (including pre-releases when `WSL_PRERELEASE=1`), downloads the `.msi` (resumable via `aria2c` when available), verifies the Authenticode signature, and installs it elevated via `msiexec`;
3. publishes new builds to this repository's Releases (`gh release upload`).

Run in an elevated PowerShell if you want the WSL MSI upgrade to happen without a UAC prompt.

## Provenance and notes

- Microsoft kernel source and `dxgkrnl`: https://github.com/microsoft/WSL2-Linux-Kernel (GPL-2.0)
- `dxgkrnl` is Microsoft's proprietary-driver-via-VMBus paravirtualization driver; `/dev/dxg` works.
- Building WSL itself from source is documented in `microsoft/WSL/doc/docs/dev-loop.md`.
- Tested on Windows 10.0.29728 with WSL 3.1.0 (pre-release) and WSL 3.0.5: boots, `/dev/dxg` present,
  network, Docker, KVM and virtiofs (mode `virtiofs=true`) all work; with `hv_pci_swiotlb=64M` the pool is
  created and published. The kernel is an unofficial build — report issues here, not to Microsoft.
