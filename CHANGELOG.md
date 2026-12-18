# Changelog

## 2.1.0 - 2026-12

Reviewed the open pull requests (#1, #29, #32) and the anomixer fork; see [docs/COMPARISON.md](docs/COMPARISON.md).

### Added
- vGPU **21.0/21.1** (620.70.04) and the missing releases 16.5, 16.6, 17.2, 18.5, 18.6, 19.6, 19.7, 19.8,
  20.3 and 20.4, taken from NVIDIA's KVM release notes.
- **SR-IOV for Ampere and newer**: installs `pve-nvidia-vgpu-helper` and enables `pve-nvidia-sriov@ALL`,
  with a built-in unit as fallback. SR-IOV virtual functions are no longer listed as separate GPUs.
- **OpenZFS 2.4 guard**: no kernel pin to 6.x when the root pool uses 2.4-only features (it would not boot);
  such releases are hidden from the menu.
- Stops with an explanation on non-x86_64 (ARM64) hosts.
- `tools/check-upstream.sh`: compares the catalog with NVIDIA release notes, the Proxmox-tested kernel
  matrix and vgpu_unlock patches; runs weekly in CI.
- Troubleshooting for SR-IOV, ZFS 2.4, Windows Fast Startup, noVNC black screen, MMIO/BAR, TDR.

### Changed
- `max_kernel` values follow the Proxmox-tested matrix (19.5 and 20.x on 7.0; 19.8, 20.4, 21.x on 7.3;
  19.3 back to 6.14).
- GPU branches follow NVIDIA's last-supported table: V100, Quadro RTX 6000/8000 and Tesla M10 up to 19.x;
  T4, Ampere, Ada, Hopper and Blackwell up to 21.x; Tesla M4 marked unsupported.
- The `nova` driver (kernel 7.x) is blacklisted next to `nouveau`.
- Secure Boot on GRUB installs also installs `shim-signed` and `grub-efi-amd64-signed` (Proxmox wiki).
- After the installation, SR-IOV users get the `qm set ... -hostpci0 <VF>,mdev=...` hint; Windows users a
  Fast Startup warning.

## 2.0.0 - 2026-12

A rewrite that keeps the original two-step flow.

### Added
- **Proxmox VE 9** (Debian 13 trixie, deb822 repositories, kernels 6.14 - 7.0); newer majors continue
  with a warning.
- **vGPU releases 16.0 - 20.2** in a data catalog (`data/drivers.tsv`) with per-release kernel limits,
  checksums and guest driver versions.
- Automatic kernel compatibility check and pinning (signed kernels with Secure Boot, ZFS warning).
- **systemd-boot** support.
- **Secure Boot**: MOK key creation and enrollment, module signing.
- Selecting **multiple GPUs** for vGPU; IOMMU-group-aware passthrough of the rest.
- `--force-support`, `--lookup-gpu`, `--list-drivers`, `--driver`, `--gpu`, `--sha256`, `--yes`,
  `--dry-run`, `--diagnose`, `--licensing`, `--uninstall`, `--skip-kernel-check`.
- NVIDIA portal `.zip` archives accepted with `--file` / `--url`.
- Unlock patches discovered from the polloloco repository at run time.
- Licensing menu (install / reinstall / remove / status); Docker iptables option for SDN; certificate
  verified token scripts.
- `profile_override.toml` template (frame rate limiter, resolution) and a per-VM hookscript for
  `vgpu_params` on native GPUs.
- Diagnostics report for bug reports.
- Test suite with mocked Proxmox commands and CI (shellcheck, Debian 11/12/13, data validation, weekly
  upstream patch check).

### Changed
- Split into `lib/*.sh` modules; no `eval`.
- State is stored in `/var/lib/proxmox-vgpu-installer/state`, the log in `/var/log/proxmox-vgpu-installer.log`.
- GPU database converted from SQLite to `data/gpu_info.psv` (1087 GPUs, merged with community updates,
  Turing unlock up to 19.x, native branches extended to current releases). `sqlite3` is no longer needed.
- VFIO modules are written to `/etc/modules-load.d/vfio.conf`; `vfio_virqfd` only on kernels < 6.2.
- Docker is installed with the compose plugin.

### Fixed
All 25 open GitHub issues and the bugs listed in [docs/ISSUES.md](docs/ISSUES.md).

## 1.1
- Added driver versions 16.2, 16.4, 17.0
- Checks for multiple GPUs, passthrough of the others using udev rules
- MD5 checksums for downloaded files
- Database of PCI IDs to determine whether a GPU is natively supported
- Docker-hosted FastAPI-DLS licensing with PowerShell and Bash token scripts
