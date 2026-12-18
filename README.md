# Proxmox vGPU installer

A Bash installer that sets up NVIDIA vGPU on **Proxmox VE 7, 8 and 9**. It works for GPUs NVIDIA supports
natively (Tesla, Quadro/RTX workstation, datacenter) and for consumer GPUs through
[vgpu_unlock-rs](https://github.com/mbilker/vgpu_unlock-rs) and the
[polloloco patches](https://gitlab.com/polloloco/vgpu-proxmox).

Background and the original guide: <https://wvthoog.nl/proxmox-7-vgpu-v3/>

## Quick start

```bash
apt install -y git
git clone https://github.com/LeonardSEO/proxmox-vgpu-installer.git
cd proxmox-vgpu-installer
./proxmox-installer.sh
```

> Since 2.0 the installer is more than one file. Downloading only `proxmox-installer.sh` no longer works;
> clone the repository or unpack its zip.

The installer runs in two steps:

1. **Host preparation**:
   - APT repositories (optional), packages, GPU detection and selection.
   - Kernel compatibility and pinning, Secure Boot keys.
   - IOMMU (GRUB **or systemd-boot**), VFIO modules, passthrough of the other GPUs.
   - vgpu_unlock, if the GPU needs it.
   - Then it reboots.
2. **Driver installation**: download or verify the host driver, patch it (unlock only), install it with DKMS,
   enable the services, check `mdevctl types`, and optionally set up licensing.

Run the script again after the reboot: it notices that step 1 is done and continues with step 2 on its own.

### Getting the driver

The host driver (`NVIDIA-Linux-x86_64-<version>-vgpu-kvm.run`) comes from the
[NVIDIA Licensing Portal](https://ui.licensing.nvidia.com), where a free evaluation is available. Either
put the file next to the script or pass it explicitly:

```bash
./proxmox-installer.sh --file /root/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run
./proxmox-installer.sh --file /root/NVIDIA-GRID-Linux-KVM-580.126.08-580.126.09-582.16.zip   # zip from the portal
./proxmox-installer.sh --url https://my.server/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run --sha256 <hash>
```

The driver file you used is remembered, so step 2 finds it again after the reboot.

## Which driver for which GPU?

Last supported branch per [NVIDIA's support matrix](https://docs.nvidia.com/vgpu/gpus-supported-by-vgpu.html)
(December 2026):

| GPU generation | Native vGPU | vgpu_unlock (consumer cards) |
|---|---|---|
| Maxwell: Tesla M60/M6 · Tesla M10 · GTX 9xx, GTX 750/750 Ti | M60/M6: **16.x** · M10: up to **19.x** | 16.x |
| Pascal (Tesla P4/P6/P40/P100, GTX 10xx, Quadro P) | **16.x only** (maintenance ended July 2026) | 16.x |
| Volta (V100, V100S) | up to **19.x** | n/a |
| Turing: Tesla T4 · Quadro RTX 6000/8000 · consumer (RTX 20xx, GTX 16xx, T1000) | T4: 16.x - **21.x** · Quadro RTX: up to 19.x | 16.x - 19.0 (as far as patches exist) |
| Ampere / Ada / Hopper (A-series, L-series, H100/H200) | 16.x - **21.x**, uses **SR-IOV** | not possible |
| Blackwell (RTX PRO 6000/5000 Blackwell) | 18.x - **21.x**, uses **SR-IOV** | not possible |

The installer only offers releases that match your GPU, your kernel, your ZFS root pool and (for unlock) an
existing patch. **16.14 is currently the best release for Pascal and Maxwell.** It builds on kernels up to 7.0.

Tesla M4/M40 and Kepler cards (K80, K40) were never vGPU capable.

Consumer Ampere, Ada and Blackwell cards (RTX 30/40/50) and workstation Ampere cards without official vGPU
support, such as the RTX A4000, cannot be unlocked.

### Kernel compatibility

Each release in [`data/drivers.tsv`](data/drivers.tsv) records the newest kernel series it is known to
build on, taken from the [Proxmox-tested matrix](https://pve.proxmox.com/wiki/NVIDIA_vGPU_on_Proxmox_VE#Software_Versions)
where available (for example 19.8, 20.4 and 21.1 on kernel 7.0 and 7.3). If your running kernel is newer, the installer offers to install and pin a compatible
`proxmox-kernel` (the `-signed` variant when Secure Boot is on). To undo the pin, run
`proxmox-boot-tool kernel unpin`.

**ZFS root on PVE 9.2+:** pools created or upgraded with OpenZFS 2.4 (kernel 7.0) can have features such as
`block_cloning_endian` that kernel 6.x cannot read. Booting such a host with a pinned 6.x kernel ends in the
initramfs shell. The installer detects this, refuses the pin and only offers releases that work with your
current kernel.

## Options

```
--step <1|2>                Force a step
--file <path> / --url <url> Host driver (.run or NVIDIA .zip)
--sha256 <hash>             Verify the driver
--driver <release>          e.g. 19.4 or 16.14 (non-interactive)
--gpu <n[,n]>               GPU number(s) to use for vGPU; the rest can be passed through
--force-support Yes|Native  Use a GPU that is missing or marked unsupported in the database
--skip-kernel-check         Do not pin an older kernel
--yes                       Accept defaults (non-interactive)
--dry-run                   Show what would happen without changing anything
--debug                     Show command output
--diagnose                  Write a diagnostics report for bug reports
--list-drivers              Show the driver catalog
--lookup-gpu <pci id>       Look up a GPU, e.g. --lookup-gpu 1eb8
--licensing                 Licensing server menu (install / reinstall / remove)
--uninstall                 Remove everything this script installed
```

The interactive menu also offers driver upgrades, download-only, a per-VM hookscript and diagnostics.

## Features

- **Multiple GPUs**: pick one or more GPUs of the same generation for vGPU. The others (with the rest of
  their IOMMU group) are bound to `vfio-pci`. GPUs that share an IOMMU group with a vGPU card are skipped,
  with a warning.
- **SR-IOV for Ampere and newer**: vGPUs on A-, L-, H- and Blackwell cards live on SR-IOV virtual
  functions. The installer installs Proxmox's `pve-nvidia-vgpu-helper` when available and enables
  `pve-nvidia-sriov@ALL.service` (or an equivalent built-in unit on older Proxmox versions), so the
  virtual functions come back after every reboot.
- **Secure Boot**: a module signing key is created at `/var/lib/dkms/mok.key` and enrolled with `mokutil`,
  and the NVIDIA modules are signed with it. You confirm the enrollment once in the blue MOK screen after
  the reboot.
- **systemd-boot** (ZFS installs) and GRUB are both supported. Both `nouveau` and the new `nova` driver
  (kernel 7.x) are blacklisted.
- **x86_64 only**: Proxmox VE 9.2+ also runs on ARM64, but NVIDIA has no vGPU driver for it. The installer
  stops with an explanation on non-x86_64 hosts.
- **Frame rate limiter, resolution, VRAM**: vgpu_unlock users get an annotated
  `/etc/vgpu_unlock/profile_override.toml` (for example `frl_enabled = 0` against the 60 Hz limit). For native
  cards, the hookscript option creates the mdev itself so it can set `vgpu_params` such as
  `frame_rate_limiter=0`.
- **Licensing**: optional [FastAPI-DLS](https://git.collinwebdesigns.de/oscar.krause/fastapi-dls) container
  with install, reinstall and remove. It generates `license_linux.sh` and `license_windows.ps1` plus the
  server certificate those scripts verify. It can disable Docker's iptables handling, which breaks Proxmox
  SDN SNAT.
  - Out of the box FastAPI-DLS only licenses 17.x and older guests.
  - The host and the VMs must use the same timezone.
- **State** lives in `/var/lib/proxmox-vgpu-installer/state`, so it no longer matters which directory you
  start from. Logs go to `/var/log/proxmox-vgpu-installer.log`.

## Keeping it up to date

Driver releases and GPU support are data, not code:

| File | Content |
|---|---|
| [`data/drivers.tsv`](data/drivers.tsv) | vGPU release, host version, max kernel, checksum, download URL, guest versions |
| [`data/gpu_info.psv`](data/gpu_info.psv) | PCI device id, name, `Yes` (unlock) / `Native` / `No`, supported branches, chip |
| `data/drivers.local.tsv`, `data/gpu_info.local.psv` | your own additions (not tracked, take precedence) |

- **Check for updates**: `tools/check-upstream.sh` compares the catalog with NVIDIA's release notes, the
  Proxmox-tested kernel matrix and the vgpu_unlock patches, and lists what is missing or wrong.
- **New NVIDIA release**: add one line to `drivers.tsv`. Host files with an unknown version still work
  with `--file`; the branch is derived from the version number.
- **Unlock patches**: these are looked up in the polloloco repository at run time, so a new patch upstream
  works without changing this repository.
- **GPU missing**: add it to `gpu_info.local.psv`, or use `--force-support`, and send a pull request.
- **CI**:
  - It runs shellcheck and the test suite on Debian 11, 12 and 13 (the bases of PVE 7, 8 and 9).
  - It validates the data files.
  - Every week it runs `tools/check-upstream.sh` and shows new releases, changed host versions,
    newly tested kernels and new unlock patches as warnings.

## Development

```bash
tests/docker-test.sh      # shellcheck + test suite in Debian 12 and 13 containers
```

The tests run the real installer against mocked Proxmox commands (`tests/mocks/mock.sh`). Add a test for
every bug you fix.

See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) for common problems and [CHANGELOG.md](CHANGELOG.md)
for what changed. [docs/ISSUES.md](docs/ISSUES.md) maps every open GitHub issue and pull request to its fix,
and [docs/COMPARISON.md](docs/COMPARISON.md) explains what was taken from the community forks.

## FAQ

**Does this work on XCP-ng, ESXi or plain Debian?** No. The script is specific to Proxmox VE (`pveversion`,
`proxmox-boot-tool`, Proxmox kernels and mdev integration).

**Can I use vGPU on two cards at once?** Yes, as long as both are supported by the same driver branch.
Select both (`--gpu 1,2`).

**My GPU is not detected as capable.** Run `./proxmox-installer.sh --lookup-gpu <id>`. If you know it works,
use `--force-support Yes` or `--force-support Native` and please report it.
