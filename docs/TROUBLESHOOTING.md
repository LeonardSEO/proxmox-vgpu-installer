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
  - FastAPI-DLS only licenses 17.x and older guests out of the box.
- **60 fps limit**:
  - With vgpu_unlock, set `frl_enabled = 0` in `/etc/vgpu_unlock/profile_override.toml`.
  - With native cards, use the per-VM hookscript (menu option 6) with `vgpu_params=frame_rate_limiter=0`.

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
