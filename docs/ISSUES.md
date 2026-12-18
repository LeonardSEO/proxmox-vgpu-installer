# Open GitHub issues and how 2.x addresses them

Status as of December 2026 for the 25 open issues in
[wvthoog/proxmox-vgpu-installer](https://github.com/wvthoog/proxmox-vgpu-installer/issues).

| # | Issue | Resolution (2.0.0 unless noted) | Test |
|---|---|---|---|
| 31 | Support Proxmox 9 | PVE 9/trixie: deb822 `.sources` repos, kernels 6.14-7.3, driver catalog up to vGPU 21.1 (2.1.0), SR-IOV and ZFS 2.4 handling (2.1.0). Newer PVE majors continue with a warning. | repos pve9, step1/step2 integration |
| 30 | VM start error `error getting device from group` | Passthrough rules are rewritten (no duplicates), GPUs sharing an IOMMU group with the vGPU card are skipped, selection bug fixed, `--diagnose` shows IOMMU groups. | multi gpu tests |
| 28 | Kernel bumped to 6.8.12 | No more hard-coded 6.5: per-release `max_kernel` in `data/drivers.tsv`, pin only when needed. | kernel selection |
| 27 | Services failed to enable | Services are enabled only after the driver is installed, only if the unit exists (`nvidia-vgpud` is gone since 17.x), with a clear error if none exist. | "vgpu-mgr enabled", "missing vgpud skipped" |
| 26 | Support GTX 750 Ti | GM107 marked as vgpu_unlock capable (16.x); `--force-support` for anything else. | "GTX 750 Ti is capable" |
| 25 | Tesla P40 no mdev types | Pascal is limited to 16.x; newer drivers are not offered and refused for `--file`. 16.14 recommended. | "Tesla P40 limited", "P4 refuses 19.x driver" |
| 24 | vGPU throttles after one use | Licensing documented and improved (timezone reminder, certificate-verified token scripts, reinstall). | licensing tests |
| 23 | RTX A4000 compatibility | Not possible: GA104 workstation cards have no vGPU support and Ampere cannot be unlocked. Documented; `--force-support` exists for experiments. | "RTX A4000 not capable" |
| 22 | Driver not working in VM (Code 43) | Matching guest driver versions are printed per release; troubleshooting guide. | "guest driver info" |
| 21 | Kernel 6.11 not supported | Kernel compatibility matrix and automatic pinning. | kernel selection |
| 20 | Docker breaks SDN SNAT | Offers `"iptables": false` in `/etc/docker/daemon.json` (merged, not overwritten), default yes when SDN is configured. | "iptables disabled" |
| 19 | Locked to 60 Hz | Annotated `profile_override.toml` (`frl_enabled = 0`), per-VM hookscript with `frame_rate_limiter=0` for native cards. | "profile override template" |
| 18 | `megadl` not installed | `megatools` is installed on demand whenever a mega.nz URL is used, in every code path. | - |
| 15 | vGPU on multiple GPUs | Select several GPUs (`--gpu 1,2`); the common driver branch is computed. | multi gpu tests |
| 14 | XCP-ng support | Out of scope, answered in the README FAQ. | - |
| 13 | Remove/reinstall licensing server | Licensing menu: install / reinstall / remove / status; `--licensing`. | "compose down on remove" |
| 12 | T1000 not detected | Database updated (TU117GL is unlock capable); `--force-support` and `--lookup-gpu`. | "T1000 is vgpu_unlock capable" |
| 11 | systemd-boot support | Kernel parameters go to `/etc/kernel/cmdline` + `proxmox-boot-tool refresh` on systemd-boot. | systemd-boot test |
| 9 | Secure Boot support | MOK key generation and enrollment, signed kernel packages, modules signed at install, step 2 waits for enrollment. | Secure Boot tests |
| 8 | nvidia-vgpu-lifecycle hookscript | Built-in per-VM hookscript generator (menu option 6) that creates the mdev and sets `vgpu_params`. | - (needs real hardware) |
| 7 | `vfio_virqfd` not needed on 6.2+ | Only added on kernels < 6.2; obsolete entry is commented out. | modules tests |
| 6 | 8.2.x not supported | Kernel matrix and pinning (the root cause was the 6.8 kernel). | kernel selection |
| 5 | Can't install unlock services (Tesla P4) | P4 is native: no unlock services; services enabled only when present. | "no vgpu_unlock for native P4" |
| 4 | Licensing function available? | Yes; menu option 5 / `--licensing`, with generated Linux and Windows scripts. | - |
| 3 | Can't jump to step 2 | State is kept in `/var/lib/proxmox-vgpu-installer/state` regardless of directory; step 2 starts automatically; old `config.txt` is imported. | "legacy STEP imported", "auto continues with step 2" |

## Other bugs fixed

- `--url` called a non-existent function (`extract_filename_from_url`).
- With several GPUs the driver list of the *last* GPU was used instead of the selected one.
- GPU number validation (`^[1-$index]$`) accepted an out-of-range number and broke with 10+ GPUs.
- GPU order was not stable (iterating an associative array twice).
- Typo `vgpu-promox` meant upgrade/remove never deleted the patch directory.
- Upgrades deleted the patches, and step 2 then could not find them.
- `config.txt` was appended to on every `--url`/`--file` and `source`d (code execution); it is now parsed.
- `source ~/.cargo/env` ran in a subshell, so `cargo` could be missing; the build result was never checked.
- `/etc/apt/keyrings` was not created before the Docker key download; `docker-compose` v1 replaced by the
  compose plugin.
- `sqlite3` was required but never installed. The database is now a plain text file.
- Debug output (`info1:`/`info2:`), duplicated conditions, `eval` of command strings.
- License scripts used `curl --insecure`; they now verify the server certificate.

## Pull requests

PR #1 (checksums, no re-download), PR #29 and PR #32 (community updates) are covered or deliberately left
out as described in [COMPARISON.md](COMPARISON.md).
