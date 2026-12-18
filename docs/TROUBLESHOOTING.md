# Troubleshooting

Always start with:

```bash
./proxmox-installer.sh --diagnose
```

This writes a single report covering kernel, IOMMU groups, driver, services, journal and `mdevctl`
output. Attach it to bug reports (check it for private data first).

## `mdevctl types` is empty

- **Wrong driver branch for the GPU.**
  - Pascal and Maxwell (P4, P40, GTX 10xx, GTX 9xx) only work with **16.x**. With 17.x or newer the driver
    loads, but `nvidia-vgpud` logs `GPU not supported by vGPU`.
  - The installer refuses such combinations unless you pass `--force-support`.
- **vgpu_unlock not loaded** (consumer cards).
  - Check `journalctl -u nvidia-vgpu-mgr` for `LD_PRELOAD ... cannot be preloaded`.
  - If you see it, `libvgpu_unlock_rs.so` was never built. Re-run step 1, which now checks the build result.
- **No reboot after the installation.** Reboot and check again.
- **A monitor or HDMI/DisplayPort cable is connected to the vGPU card.** Unplug it and reboot; on several
  consumer cards a connected display stops the vGPU types from appearing.
- **Workstation card in display mode** (RTX A5000/A6000, A40, L40/L40S, RTX Ada or Blackwell workstation
  cards). If `lspci` lists the card as `VGA compatible controller` instead of `3D controller`, its display
  outputs are still enabled and vGPU does not work. Switch it with NVIDIA's *Display Mode Selector* (from
  the NVIDIA Licensing Portal): `./displaymodeselector --gpumode physical_display_disabled`, then reboot.
  The installer warns about this in step 1.
- **Tesla P4 (or another native card) offers P40 profiles**: vgpu_unlock is loaded, usually because a
  consumer card was selected as well. vgpu_unlock presents the native card as another model. Use native
  cards on their own, without vgpu_unlock (the installer asks before mixing them).

## Services `nvidia-vgpud` / `nvidia-vgpu-mgr` do not exist

These unit files are installed **by the NVIDIA driver**, so they only exist after step 2.

- `nvidia-vgpud` no longer exists since vGPU 17.x. Only `nvidia-vgpu-mgr` is used, and the installer
  handles both cases.
- If neither unit exists, the driver installation failed. Check `/var/log/nvidia-installer.log`.

## DKMS build fails / "kernel X not supported"

- The driver is older than your kernel. Re-run step 1 (or `--driver <release>`): it offers to pin a
  compatible kernel, or you can pick a newer release.
- Missing headers: `apt install proxmox-headers-$(uname -r)`.

## VM fails to start: `error getting device from group NN: Input/output error`

- The GPU is bound to `vfio-pci`, or shares an IOMMU group with a GPU that is.
  - Check `/etc/udev/rules.d/90-vfio-pci.rules` and the IOMMU groups in the diagnostics report.
  - Use other slots or enable ACS in the BIOS.
- Several Tesla cards plus consumer cards in one host: only cards of one generation can share a driver
  branch. Pass the others through.

## Windows guest shows Code 43

- The guest driver must belong to **the same vGPU release** as the host driver. The installer prints the
  matching guest versions at the end of step 2.
- Use the GRID/vGPU guest driver, not the GeForce driver.
- With unlocked consumer cards, a Quadro-type profile (`-Q`) is usually most reliable.
- Unlicensed guests are throttled after about 20 minutes (see below).

## Performance drops after a while / locked to a low frame rate

- **Unlicensed vGPU**: performance is limited after ~20 minutes. Set up licensing (menu option 5).
  - Host and VMs must use the same timezone.
  - Stock FastAPI-DLS only licenses guests up to 17.x out of the box. For 18.x/19.x, FastAPI-DLS 2.x
    needs `gridd-unlock-patcher` inside the guest; 20.x/21.x is not guaranteed. This installer does not
    patch guest binaries automatically.
  - The installer verifies `https://<host>:<port>/-/health` against the generated certificate and shows
    failures without using `curl -k`. Check container logs with
    `docker compose -f /opt/docker/fastapi-dls/docker-compose.yml logs --tail=50`.

- **60 fps limit**:
  - With vgpu_unlock, set `frl_enabled = 0` in `/etc/vgpu_unlock/profile_override.toml`.
  - With native cards, use the per-VM hookscript (menu option 6) with `vgpu_params=frame_rate_limiter=0`.

## Mirror download says HTML page/CrowdSec challenge

The community Alist mirror (`alist.homelabproject.cc`) is not an NVIDIA server. Direct downloads can be
replaced by a browser challenge or an HTML page. The installer rejects that response and leaves no
partial file behind. Retry later, download the NVIDIA package from the official Licensing Portal and pass
`--file`, or explicitly opt in to `--lxc-fallback` (experimental browser container). `--guest-drivers`
only downloads guest drivers when the mirror has separate files; otherwise use the full NVIDIA portal zip.

Mirror downloads are never trusted implicitly. A host driver is only accepted when its SHA256 matches
the 9th column of `data/drivers.tsv`/`drivers.local.tsv` or the value given with `--sha256 <hash>`;
otherwise the installer stops before downloading. Compute it on a machine you trust from the official
NVIDIA file: `sha256sum NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run`. For a zip, the hash refers to the
extracted `*-vgpu-kvm.run`. Files pulled back through the browser-LXC fallback are checked against the
same hash. The container's noVNC/VNC services listen only on container loopback (`127.0.0.1:6080/5901`),
not on the network.

## Experimental merged-driver builder

`./proxmox-installer.sh --merged-driver 19.6` runs third-party vGPU-Unlock-Patcher code as root after
step 1. Place the required NVIDIA `.run` input(s) in the work directory or pass one with `--file`; see
`data/merged.tsv` for exact names, pinned commits and per-file `vgpu_sha256`/`gnrl_sha256`/`grid_sha256`
columns. Every input used is verified against its pinned SHA256; a missing or mismatching hash stops the
build before `patch.sh` runs. Add local overrides in `data/merged.local.tsv` (same 12-column format).
`general-merge` also needs the matching consumer
`.run`. The patcher can take several minutes and replaces the installed NVIDIA driver only if you confirm
(or pass `--merged-install`). Failure leaves the normal installation path untouched.

## Secure Boot key backup

Before using or recreating an existing module signing key, the installer keeps a root-only copy of only
`mok.key` and `mok.pub` under `/var/lib/proxmox-vgpu-installer/mok-backup/<cert-hash>/` (directory 0700,
key 0600). Run `./proxmox-installer.sh --backup-mok` to make or verify this backup manually.

## Old kernels and `--cleanup-kernels`

`--cleanup-kernels` previews `apt-get -s autoremove`, filters to old Proxmox kernel/header/module packages,
always preserves the running and pinned kernel, and asks before purging (default no). Use `--dry-run` to
only show what would be removed.

## Proxmox SDN SNAT stops working after installing licensing

Docker's iptables rules interfere with SDN. The licensing setup offers to set `"iptables": false` in
`/etc/docker/daemon.json`; published ports keep working.

## Secure Boot

The NVIDIA modules must be signed with an enrolled key.

- Step 1 creates `/var/lib/dkms/mok.key` and asks for a one-time password.
- After the reboot, choose **Enroll MOK → Continue → Yes**, enter that password and reboot. The screen
  times out after a few seconds, so be ready (iDRAC/IPMI console on servers).
- Step 2 refuses to continue until `mokutil --test-key /var/lib/dkms/mok.pub` reports the key as enrolled.

## Ampere and newer: no vGPU types / no virtual functions

A-, L-, H- and Blackwell cards create vGPUs on SR-IOV virtual functions (VFs).

- Check that SR-IOV and "Above 4G decoding" are enabled in the BIOS/UEFI.
- `lspci -d 10de:` should list the physical card plus many VFs (for example `01:00.4`, `01:00.5`, ...).
- If they are missing, check `systemctl status pve-nvidia-sriov@ALL` (or `nvidia-vgpu-sriov` on Proxmox
  versions without `pve-nvidia-vgpu-helper`).
- Give each VM a **virtual function**, not the physical card: `qm set <vmid> -hostpci0 01:00.4,mdev=nvidia-<type>`.
  A PCI resource mapping containing all VFs lets Proxmox pick a free one.

## ZFS root: "kernel cannot import this ZFS root pool"

Pools created by or upgraded on PVE 9.2+ (OpenZFS 2.4) can use features that kernel 6.x cannot read.
Pinning such a host to kernel 6.x leaves it in the initramfs shell, so the installer refuses.

- Choose a driver release that supports your current kernel (16.14 for Pascal/Maxwell supports 7.0).
- Pool features cannot be turned off. If you must run an old kernel, reinstall from a PVE 9.1 ISO and
  hold the kernel (`apt-mark hold`) before the pool is upgraded. Back up `/etc/pve` and your VMs first.
- If you are already stuck in the initramfs shell: choose the previous (7.x) kernel in the boot menu, then
  run `proxmox-boot-tool kernel unpin`.

## A NIC or other device is bound to vfio-pci after removing a GPU

Passthrough rules written by installer versions before 2.2 matched only the PCI address. When a card is
removed, a different device (often a network card) can take that address and gets bound to vfio-pci.

- Run `./proxmox-installer.sh --uninstall` and answer yes to removing the passthrough rules, or delete
  `/etc/udev/rules.d/90-vfio-pci.rules`. Then `update-initramfs -u -k all` and reboot.
- Also look for hand-written `options vfio-pci ids=...` lines in `/etc/modprobe.d/*.conf`; they bind every
  device with those ids. `--uninstall` and `--diagnose` list them.
- Since 2.2 the rules also match vendor and device id and never bind PCI bridges, so this cannot recur.

## Linux guest: `RmInitAdapter failed` or `nvidia-smi` hangs

- If the VM has a virtual IOMMU (`viommu` in Hardware → Machine), set it to `VirtIO` or remove it. The
  Intel vIOMMU breaks the vGPU guest driver.
- Check the guest driver belongs to the same vGPU release as the host driver.

## Linux guest driver does not build (`GPL-incompatible module ... uses GPL-only symbol`)

The guest kernel was built with a different compiler than the one the driver build uses. Install the
compiler version the kernel was built with (see `cat /proc/version`), e.g. on Ubuntu 22.04 with a newer
kernel: `sudo apt install gcc-12 && sudo update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-12 12`,
then run the `.run` installer again with `--dkms`.

## Transcoding or CUDA does not work in the VM (Plex, Jellyfin, ffmpeg, Ollama)

- Use a **Q profile** (e.g. `GRID P40-2Q`). A and B profiles are for virtual apps and desktops and do not
  offer NVENC/CUDA the same way; ffmpeg then reports `CUDA_ERROR_NOT_SUPPORTED`.
- An unlicensed guest is throttled after about 20 minutes; set up licensing.

## Questions that come up often

- **Different profile sizes on one GPU** (e.g. one 16 GB and two 2 GB VMs): every vGPU on a physical GPU
  must use the same profile. Mixed sizes ("heterogeneous mode") only exist on some data center GPUs with
  vGPU 17 and newer; consumer cards report `heterogeneous mode is not supported`. With vgpu_unlock,
  `profile_override.toml` can set a different frame buffer per VM (`[mdev.<uuid>]` sections); this is
  community territory and untested here.
- **vGPU in LXC containers**: not possible. Containers use the host driver directly; the vGPU host driver
  only serves VMs. A "merged" host+guest driver exists in the community but is not supported here.
- **Pascal cards on 17.x and newer** by copying `vgpuConfig.xml` from a 16.x driver: unsupported and not
  offered. Use 16.x, which builds on current kernels.
- **Several GPUs**: several native cards (including all four GPUs of a Tesla M10) can be used at once.
  Consumer cards with vgpu_unlock should be one model; pass other cards through.
- **Not working**: P106-100 mining cards (no vgpu_unlock mapping), Tesla M4/M40, consumer Ampere and newer.
  An external Thunderbolt GPU switched on and off next to a vGPU card can crash the host; this is a
  hotplug problem outside this installer.

## Windows guest: blue screen or no vGPU after a shutdown

Windows "Fast Startup" (hybrid shutdown) breaks the vGPU on the next boot. Disable it in the guest:
Control Panel → Power Options → "Choose what the power buttons do" → untick Fast startup, or run
`powercfg -h off` as administrator.

## Black noVNC console after installing the guest driver

Once the NVIDIA guest driver is active, the Proxmox noVNC console usually shows a black screen: the vGPU
is now the primary display. This is expected.

- Use remote desktop software in the guest (RDP, Parsec, Sunshine/Moonlight, x11vnc on Linux).
- To keep a working console, set the VM display to `VirtIO-GPU` or `Standard VGA`, and in Windows set the
  NVIDIA display as primary only for the remote session.

## Large profiles fail, VM does not start or crashes under load

- **BAR / MMIO space**: profiles with a lot of VRAM need a large 64-bit MMIO window. Enable "Above 4G
  decoding" (and Resizable BAR if the board offers it) in the host BIOS. For OVMF guests with big profiles,
  raise the guest's PCI hole, e.g. `args: -fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=65536`.
- **iGPU as primary display**: some boards disable Above 4G decoding or limit BAR space while the iGPU is
  primary. Try the discrete GPU as primary or update the BIOS.
- **Windows TDR (display driver stopped responding)** on long compute jobs: raise the TDR timeout in the
  guest (`HKLM\System\CurrentControlSet\Control\GraphicsDrivers`, DWORD `TdrDelay`, e.g. `60`) and reboot.
- **AI workloads on small profiles** (for example Ollama falling back to CPU): the model must fit in the
  profile's frame buffer. Pick a larger profile or a smaller model.
