# Community forks and pull requests

This compares 2.1.0 with the open upstream pull requests and with
[anomixer/proxmox-vgpu-installer](https://github.com/anomixer/proxmox-vgpu-installer) (v1.91, the most
active fork, which also continues PR #29 and PR #32). It lists what was adopted, what was done differently
and what was left out, with the reason. Checked in December 2026.

## Pull requests on wvthoog/proxmox-vgpu-installer

| PR | Content | Status in 2.1.0 |
|---|---|---|
| [#1](https://github.com/wvthoog/proxmox-vgpu-installer/pull/1) | Checksum for the driver file; no download if the file already exists | Covered: an existing file is reused, md5 from the catalog or `--sha256` is verified. |
| [#29](https://github.com/wvthoog/proxmox-vgpu-installer/pull/29) | PTHyperdrive's update: more drivers and patches, updated GPU database | Its successor is the anomixer fork (same layout). The database was merged; driver data was re-checked against NVIDIA. |
| [#32](https://github.com/wvthoog/proxmox-vgpu-installer/pull/32) | anomixer's Proxmox 8/9 update | See below. |

## Adopted from the anomixer fork (and improved)

| Feature | Fork | 2.1.0 |
|---|---|---|
| **SR-IOV for Ampere+** via `pve-nvidia-vgpu-helper` | Offers to run `pve-nvidia-vgpu-helper setup` interactively and enables `pve-nvidia-sriov@ALL` | Installs the helper non-interactively when the repository has it, enables `pve-nvidia-sriov@ALL`, falls back to an equivalent own unit on older Proxmox, reports the number of VFs, skips VFs during GPU detection, prints how to assign a VF. |
| **OpenZFS 2.4 root pool check** | Stops the whole script when `block_cloning_endian` is active and unlock mode wants a 6.x kernel | Checks every kernel pin (native and unlock), hides releases that would need an impossible pin and keeps offering the ones that work. |
| **ARM64 notice** | README only | The installer stops on non-x86_64 hosts with an explanation. |
| **Guest and host FAQ** (BAR1, MMIO, noVNC, TDR, small profiles) | `FAQ.md` | Rewritten as part of [TROUBLESHOOTING.md](TROUBLESHOOTING.md), plus Windows Fast Startup from the Proxmox wiki. |
| **Compatibility matrix in the README** | Hand-written | Based on NVIDIA's support matrix and the Proxmox-tested table; the data files drive the installer. |
| **GPU database updates** | `gpu_info.db` (SQLite) | Merged into `data/gpu_info.psv` in 2.0.0; branches updated to NVIDIA's last-supported table in 2.1.0. |

## Data corrections compared to the fork

Checked against NVIDIA's "Linux with KVM" release notes and the Proxmox wiki:

- 16.10 and 16.11 use host drivers **535.247.02** and **535.261.04**; the fork lists 535.247.01 and
  535.261.03, which are the guest driver versions.
- 19.3 is 580.105.06; the fork's file name says 580.150.06.
- The fork states that 19.x needs kernel 6.16 or older. Proxmox tested 19.5 on 7.0 and 19.8 on 7.0 and 7.3.
- Missing in the fork: 16.6, 17.2, 18.5, 18.6, 19.6, 19.7, 19.8, 20.3, 20.4, **21.0 and 21.1**.
- V100, Quadro RTX 6000/8000 and Tesla M10 are supported up to 19.x; Tesla T4, Ampere, Ada, Hopper and
  Blackwell up to 21.x; Tesla M4 was never supported.

`tools/check-upstream.sh` repeats these checks automatically every week, so the catalog does not drift again.

## In 2.x but not in the fork

- systemd-boot support (ZFS installs boot with systemd-boot, not GRUB).
- Selecting several GPUs for vGPU; IOMMU-group-aware passthrough of the others.
- Docker `iptables: false` for Proxmox SDN (#20); licensing reinstall/remove menu.
- Token scripts verify the licensing server certificate (the fork uses `curl -k`).
- Frame rate limiter: `profile_override.toml` template and per-VM hookscript with `vgpu_params`.
- `nova` driver blacklist for kernel 7.x.
- Data-driven catalog: new releases and GPUs need no code change.
- No `eval`; `--dry-run`, `--diagnose`, `--yes` for automation.
- Test suite with mocked Proxmox commands, shellcheck and CI on Debian 11/12/13.

## Left out on purpose

| Fork feature | Reason |
|---|---|
| Automatic host and guest driver downloads from an Alist mirror | The files are NVIDIA's licensed software redistributed by a third party. The installer uses the official NVIDIA Licensing Portal (`--file`/`--url` with your own location). |
| Browser-in-LXC downloader (headless Chromium container to fetch files) | Exists only to automate the mirror above; it adds a container, a browser and an HTTP API on the host. |
| "Merged driver" builder (vGPU-Unlock-Patcher, option 7) | Experimental; needs separate GRID and consumer `.run` files per version and replaces the normal install path. Can be revisited when it is maintained upstream with a stable interface. |
| `old/` folder with every previous script version | History belongs in git, not in the working tree. |
