# Changelog

## 2.2.0 - 2026-12

Fixes for problems reported in the comments on the original blog post.

### Fixed
- Mirror downloads, the browser-LXC fallback and merged-driver inputs are now verified against pinned
  SHA256 values before they are used as root. Mirror host drivers require a pinned hash (catalog or
  `--sha256`); zips are checked after extracting the `*-vgpu-kvm.run`; merged inputs fail closed on a
  missing/mismatched hash. Host SHA256 pins for 18.0, 19.4, 19.5 and 19.6 are included; other mirror
  releases require `--sha256`, and GNRL/GRID hashes must be pinned in `data/merged.local.tsv` before
  `general-merge` is accepted. noVNC now listens only on container loopback `127.0.0.1:6080`.
- Passthrough rules now match vendor and device id as well as the PCI address, and never bind PCI bridges.
  Before, a NIC that took the address of a removed GPU was bound to vfio-pci.
- `--uninstall` removes the passthrough rules by default, reloads udev, rebuilds the initramfs, and lists
  hand-written `options vfio-pci ids=` lines that keep devices bound.
- Driver files the installer finds on its own must be owned by root and not group/world writable, and are
  never run with a wrong checksum.
- `tools/check-upstream.sh` validates remote patch names before comparing them; the CI workflow is read-only.

### Added
- Complete Linux/Windows guest driver versions for all 45 releases in `data/drivers.tsv`; upstream
  checking now validates guest columns and reports fork-only GPU IDs.
- Opt-in unofficial Alist mirror downloads (`--mirror`, `--guest-drivers`, `--lxc-fallback`) with
  HTML-challenge detection, checksum verification and an optional isolated browser-LXC fallback.
- Experimental merged-driver builder (`--merged-driver`, `--merged-mode`, `--list-merged-drivers`)
  with pinned patcher commits and its own catalog (`data/merged.tsv`).
- Secure Boot key backup (idempotent, root-only) and `--backup-mok`.
- Safe `--cleanup-kernels`/menu action: previews `apt-get autoremove`, preserves running and pinned
  kernels and only purges after confirmation.
- Interactive GPU override prompt for unsupported/unknown cards (`u` for unlock, `n` for Native).
- Certificate-verified FastAPI-DLS healthcheck in install and status/diagnostics; clearer 18.x+ warning.
- Warning and confirmation when a native card is combined with a vgpu_unlock card (vgpu_unlock makes the
  native card look like another model, e.g. a Tesla P4 with P40 profiles).
- Warning when a workstation card is still in display mode (VGA controller), with the Display Mode
  Selector command.
- `--native-overrides` (experimental): profile overrides for native cards through vgpu_unlock-rs with
  `unlock = false`.
- Troubleshooting: connected monitors, display mode, Linux guest vIOMMU, guest gcc mismatch, Q profiles for
  transcoding/CUDA, mixed profile sizes, LXC, unsupported cards.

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
- OpenZFS 2.4 guard now covers `block_cloning_endian`, `dynamic_gang_header` and `physical_rewrite`.
- `blacklist nova` added next to `nova_core`/`nova_drm`. `pve-nvidia-vgpu-helper setup` remains unused
  because our idempotent setup already covers it; see `docs/COMPARISON.md`.
All 25 open GitHub issues and the bugs listed in [docs/ISSUES.md](docs/ISSUES.md).

## 1.1
- Added driver versions 16.2, 16.4, 17.0
- Checks for multiple GPUs, passthrough of the others using udev rules
- MD5 checksums for downloaded files
- Database of PCI IDs to determine whether a GPU is natively supported
- Docker-hosted FastAPI-DLS licensing with PowerShell and Bash token scripts
