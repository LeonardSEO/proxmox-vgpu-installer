# NVIDIA vGPU Installer for Proxmox VE

Share one NVIDIA GPU across multiple virtual machines on **Proxmox VE 7, 8 or 9**. This Bash installer matches your GPU to a host driver, checks the Proxmox kernel and sets up the host for vGPU.

**[Open the GPU Compatibility Checker →](https://leonardseo.github.io/proxmox-vgpu-installer/)**

Search by model, PCI ID or chip. Filter by kernel series and expand a GPU to see matching host drivers. Community releases still require a matching patch.

![Example deployment with one NVIDIA GPU providing a separate vGPU to each of three Proxmox VMs](docs/vgpu-topology.svg)

**[Quick start](#quick-start)** · [GPU compatibility](#gpu-compatibility) · [CLI options](#cli-options) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Changelog](CHANGELOG.md)

Forked from **[wvthoog/proxmox-vgpu-installer](https://github.com/wvthoog/proxmox-vgpu-installer)**. Thanks to [wvthoog](https://github.com/wvthoog) for the original installer and [Proxmox vGPU guide](https://wvthoog.nl/proxmox-7-vgpu-v3/).

## Quick start

### 1. Check your GPU

Use an **x86_64 Proxmox VE host** with Bash 4.4 or newer. Install Git with `apt install git` if needed. Clone the full repository so the script can load its libraries and hardware catalog.

```bash
git clone https://github.com/LeonardSEO/proxmox-vgpu-installer.git
cd proxmox-vgpu-installer
lspci -nn | grep -Ei 'VGA|3D controller'
```

Find the NVIDIA ID in brackets. For example, a Tesla T4 shows `[10de:1eb8]`. Use the **last four digits** for the lookup. Both commands below read local data and work without root.

```bash
./proxmox-installer.sh --lookup-gpu 1eb8
./proxmox-installer.sh --list-drivers
```

The fourth field tells you how the installer handles the card. The next field lists driver branches for that PCI ID. See [GPU compatibility](#gpu-compatibility) before choosing a release.

### 2. Prepare the host

> [!IMPORTANT]
> Schedule a reboot and make sure you have console access. The installer can change APT sources, boot parameters, kernel selection and PCI device bindings. Review the IOMMU groups before assigning other GPUs to passthrough.

Enable Intel VT-d or AMD-Vi in firmware. For cards that use SR-IOV, also enable SR-IOV and Above 4G Decoding. Run the installer as **root** from the repository directory.

```bash
./proxmox-installer.sh
```

Choose **New vGPU installation**, select the GPU numbers and review the proposed driver and kernel. The installer configures IOMMU and VFIO, updates the initramfs and offers to reboot. With Secure Boot enabled, confirm the signing key in the MOK enrollment screen during reboot.

<details>
<summary><strong>Already have a driver package? Use a local file or a trusted URL</strong></summary>

Download the Linux KVM host driver from the [NVIDIA Licensing Portal](https://ui.licensing.nvidia.com). Keep the file available through the reboot. You can place the original `.run` file next to the script or start the installer with one of these commands. The examples use vGPU 19.4.

```bash
./proxmox-installer.sh --file /root/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run
./proxmox-installer.sh --file /root/NVIDIA-GRID-Linux-KVM-580.126.08-580.126.09-582.16.zip
```

For a direct download, set `DRIVER_URL` to the URL of the `.run` file and `DRIVER_SHA256` to its trusted SHA-256 digest.

```bash
./proxmox-installer.sh --url "$DRIVER_URL" --sha256 "$DRIVER_SHA256"
```

</details>

### 3. Resume and verify

After reboot, return to the same directory and run the installer again as root. It reads the saved selection, installs the host driver with DKMS and starts the vGPU services.

```bash
./proxmox-installer.sh
```

Check that the driver sees the GPU and that Proxmox has vGPU profiles to assign.

```bash
nvidia-smi
mdevctl types
```

In Proxmox, open **VM → Hardware → Add → PCI Device** and choose an **MDev Type**. On SR-IOV cards, select a separate virtual function for each VM. Install the matching NVIDIA guest driver inside each VM and configure licensing.

If the profile list is empty, run `./proxmox-installer.sh --diagnose` and follow the [troubleshooting guide](docs/TROUBLESHOOTING.md).

## GPU compatibility

| Lookup result | What it means | Examples |
| --- | --- | --- |
| `Native` | The GPU supports vGPU directly. Check the branch for your exact model. | Tesla P4 and P40 (16.x), T4 (through 21.x), A10 (SR-IOV) |
| `Yes` | The community path uses [vgpu_unlock-rs](https://github.com/mbilker/vgpu_unlock-rs) and a matching [polloloco patch](https://gitlab.com/polloloco/vgpu-proxmox). | Selected Maxwell and Pascal cards (16.x) and Turing cards (up to 19.0, patch dependent) |
| `No` | The catalog marks this device as unsupported for vGPU. | GeForce RTX 30, 40 and 50 series, RTX A4000, Tesla M40 |
| No match | Check the device ID against the [GPU database](data/gpu_info.psv) and [NVIDIA support matrix](https://docs.nvidia.com/vgpu/gpus-supported-by-vgpu.html). | New or unlisted PCI IDs |

**Model matters.** The Tesla M60 and M6 use 16.x, while the M10, V100 and Quadro RTX 6000/8000 have entries through 19.x. For Pascal cards, the [driver catalog](data/drivers.tsv) lists 16.14 with a maximum kernel series of 7.0. Use the same model or generation for a multi-GPU setup. All selected cards must share a driver branch.

### Kernel compatibility

The [driver catalog](data/drivers.tsv) records the newest known kernel series for each release, using the [Proxmox compatibility table](https://pve.proxmox.com/wiki/NVIDIA_vGPU_on_Proxmox_VE#Software_Versions) where available. If your kernel is newer, the installer may offer to install and pin a compatible kernel. To remove an existing pin, run `proxmox-boot-tool kernel unpin`.

> [!WARNING]
> On a ZFS root pool, newer features such as `block_cloning_endian` can prevent an older kernel from importing the pool at boot. The installer checks for incompatible ZFS features before offering a downgrade. If it blocks a kernel pin, choose a driver that builds on your current kernel.

## CLI options

Run `./proxmox-installer.sh --help` for the full reference. The interactive menu also offers upgrades, driver downloads and per-VM hookscripts.

<details>
<summary><strong>Installation, diagnostics and removal flags</strong></summary>

```
--step <1|2>                Force a step
--file <path> / --url <url> Host driver (.run or NVIDIA .zip)
--sha256 <hash>             Verify the .run file
--driver <release>          Choose a release, e.g. 19.4 or 16.14
--gpu <n[,n]>               GPU number(s) to use for vGPU; the rest can be passed through
--force-support Yes|Native  Use a GPU that is missing or marked unsupported in the database
--skip-kernel-check         Do not pin an older kernel
--native-overrides          Native GPUs: use profile_override.toml via vgpu_unlock-rs with unlock = false (experimental)
--mirror                    Download the host driver from the unofficial Alist mirror (opt-in)
--guest-drivers linux|windows|both  Also download guest drivers from that mirror (requires --mirror)
--lxc-fallback              On a mirror HTML challenge, use the experimental browser-LXC fallback
--merged-driver <release>   Experimental merged driver with vGPU-Unlock-Patcher
--merged-mode <mode>        vgpu-kvm (default) or general-merge
--list-merged-drivers       Show supported merged-driver combinations
--backup-mok                Back up the Secure Boot signing key and certificate
--cleanup-kernels           Preview/remove old unused Proxmox kernel packages
--yes                       Accept defaults (non-interactive)
--dry-run                   Preview the installation steps
--debug                     Show command output
--diagnose                  Write a diagnostics report for bug reports
--list-drivers              Show the driver catalog
--lookup-gpu <pci id>       Look up a GPU, e.g. --lookup-gpu 1eb8
--licensing                 Licensing server menu (install / reinstall / remove)
--uninstall                 Choose which installed components to remove
```

</details>

**Removal** is interactive. The installer leaves IOMMU kernel parameters and VFIO modules in place.

## Host configuration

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
  server certificate those scripts verify. The installer offers to disable Docker’s iptables handling to avoid conflicts with Proxmox SDN SNAT.
  - Out of the box FastAPI-DLS only licenses guests up to 17.x. For 18.x/19.x, FastAPI-DLS 2.x needs
    `gridd-unlock-patcher` in the guest; 20.x/21.x is not guaranteed. The installer does not patch guest
    binaries automatically. A certificate-verified `/-/health` check is shown during install and in
    the licensing status/diagnostics.
  - The host and the VMs must use the same timezone.
- **Community mirror (unofficial)**: `--mirror` downloads host drivers from
  `alist.homelabproject.cc/p/foxipan/vGPU/` via its Alist API. This is a third-party host, not NVIDIA;
  files can be unavailable or replaced by an HTML/CrowdSec challenge. Mirror downloads are fail-closed:
  the host driver must match a pinned SHA256 in the 9th column of `data/drivers.tsv` (or
  `drivers.local.tsv`) or passed with `--sha256 <64-hex-hash>`. For a zip, the extracted
  `*-vgpu-kvm.run` is checked; the zip itself is only a container. Without a pinned hash the mirror
  download is refused. Without `--mirror`, the NVIDIA Licensing Portal remains the default.
  Pinned host hashes are included for vGPU 18.0, 19.4, 19.5 and 19.6; for other releases pass
  `--sha256` or add the hash to your local catalog.
  `--guest-drivers linux|windows|both` saves matching guest installers under the work directory when
  the mirror offers separate files. `--lxc-fallback` (or an interactive yes) can retry through an
  isolated browser LXC; this fallback is experimental and needs `pct`/`pveam` and disk space. Files
  pulled back from the container are checked against the same pinned SHA256 before use. noVNC/VNC
  listen only on container loopback (never exposed on the network).
- **Experimental merged driver**: `--merged-driver <release>` builds with the third-party
  vGPU-Unlock-Patcher (supports 17.3, 18.0, 19.4, 19.5 and 19.6; pinned commits in `data/merged.tsv`).
  It needs the listed NVIDIA `.run` input(s) via `--file` (or the work directory), is only available after
  step 1, and replaces the normal step 2 when installed. Pass `--merged-install` for non-interactive
  installation. Every input used is checked against its per-file SHA256 in `data/merged.tsv` (columns
  `vgpu_sha256`, `gnrl_sha256`, `grid_sha256`); missing or mismatching hashes stop the build. Add your
  hashes in `data/merged.local.tsv` (same format, takes precedence) or update the catalog.
  The vGPU input hashes for 18.0, 19.4, 19.5 and 19.6 are pinned; GNRL/GRID input hashes are
  intentionally left for the user to pin from their NVIDIA files before using `general-merge`.
- **State** lives in `/var/lib/proxmox-vgpu-installer/state`, so it no longer matters which directory you
  start from. Logs go to `/var/log/proxmox-vgpu-installer.log`.

## Catalog maintenance

Local files take precedence over the bundled data. Both formats use a pipe (`|`) as the delimiter.

| File | Content |
|---|---|
| [`data/drivers.tsv`](data/drivers.tsv) | vGPU release, host version, max kernel, MD5, download URL, guest versions, notes, optional SHA256 (9th column) |
| [`data/gpu_info.psv`](data/gpu_info.psv) | PCI device id, name, `Yes` (unlock) / `Native` / `No`, supported branches, chip |
| [`data/merged.tsv`](data/merged.tsv) | Experimental merged-driver patcher branches, pinned commits, input files and per-file SHA256 columns |
| `data/drivers.local.tsv`, `data/gpu_info.local.psv`, `data/merged.local.tsv` | your own additions/overrides (not tracked, take precedence) |

- **GPU audit**: The [NVIDIA GPU catalog audit](https://github.com/LeonardSEO/proxmox-vgpu-installer/actions/workflows/gpu-audit.yml) runs every Monday
  at 06:27 UTC, on relevant changes to main and on manual dispatch from main. The run summary
  lists missing Linux PCI IDs, model name differences and vGPU release limits.
  Run the read-only audit locally with `python3 tools/gpu_audit.py` (Python 3.9+).
- **Automatic merges**: Ready PRs targeting `main` are squash-merged after the Codex
  connector reports a completed review with no findings and all five CI jobs pass
  on the same commit. Drafts and requests for changes block merging. Keep a PR in
  draft while it needs human review. The manual merge workflow only previews decisions.
- **GPU updates**: New [NVIDIA vGPU matrix](https://docs.nvidia.com/vgpu/gpus-supported-by-vgpu.html)
  names go into `data/nvidia-vgpu-models.txt` for review. The workflow refreshes one ready PR from
  `automation/nvidia-vgpu`. It only adds missing PCI IDs with an exact NVIDIA Linux/KVM model
  match, an unambiguous NVIDIA device mapping, a chip label from pci.ids and at least one
  compatible full driver branch. Existing GPU rows stay unchanged. Automated checks do not verify
  subsystem IDs or test physical hardware. Keep manual edits off the generated branch.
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

[![CI](https://github.com/LeonardSEO/proxmox-vgpu-installer/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/LeonardSEO/proxmox-vgpu-installer/actions/workflows/ci.yml)

```bash
tests/docker-test.sh      # shellcheck + test suite in Debian 11, 12 and 13 containers
```

Run the tests in disposable containers because they modify `/etc`. They run the real installer against mocked Proxmox commands (`tests/mocks/mock.sh`). Add a test for
every bug you fix.

See the [troubleshooting guide](docs/TROUBLESHOOTING.md) for common problems and the [changelog](CHANGELOG.md) for release history.

## License

LeonardSEO’s original contributions are licensed under [MITNC-1.0](LICENSE). Upstream material remains under [MIT](LICENSE).
