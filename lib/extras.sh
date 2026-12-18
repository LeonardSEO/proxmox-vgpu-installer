# shellcheck shell=bash
# Diagnostics, per-VM hookscript (#8) and uninstall.

# Collect everything needed for a bug report into one file (#22, #25, #30).
run_diagnostics() {
    local out="${1:-$SCRIPT_DIR/vgpu-diagnostics-$(date +%Y%m%d-%H%M%S).txt}"
    log_info "Collecting diagnostics into $out"
    {
        section() { printf '\n===== %s =====\n' "$1"; }
        section "installer";  echo "version $SCRIPT_VERSION"; cat "$STATE_FILE" 2>/dev/null
        section "pveversion"; pveversion -v 2>&1 | head -n 20
        section "kernel";     uname -a; cat /proc/cmdline
        section "pinned kernel"; proxmox-boot-tool kernel list 2>&1
        section "bootloader"; detect_bootloader
        section "secure boot"; mokutil --sb-state 2>&1
        section "iommu";      ls /sys/class/iommu 2>&1; dmesg 2>/dev/null | grep -iE 'DMAR|IOMMU|AMD-Vi' | tail -n 20
        section "gpus";       lspci -Dnnk | grep -A3 -E '\[03(00|02)\]:.*\[10de:'
        section "iommu groups"
        local g d
        for g in /sys/kernel/iommu_groups/*; do
            for d in "$g"/devices/*; do
                [[ -e "$d" ]] || continue
                grep -q 0x10de "$d/vendor" 2>/dev/null && printf 'group %s: %s\n' "${g##*/}" "$(lspci -nns "${d##*/}")"
            done
        done
        section "vfio rules"; cat "$VFIO_RULES" 2>&1
        section "vfio-pci ids (modprobe.d)"; grep -HnE 'vfio[-_]pci' "$MODPROBE_D"/*.conf 2>&1
        section "modules";    lsmod | grep -E 'nvidia|vfio|nouveau|mdev'
        section "nvidia-smi"; nvidia-smi 2>&1 | head -n 30; nvidia-smi vgpu 2>&1 | head -n 30
        section "mdevctl types"; mdevctl types 2>&1 | head -n 60
        section "mdev devices";  mdevctl list 2>&1
        section "vgpu_unlock";   ls -l "$VGPU_UNLOCK_LIB" 2>&1; cat /etc/systemd/system/nvidia-vgpu*.service.d/*.conf 2>&1
        section "services";      systemctl status --no-pager nvidia-vgpud nvidia-vgpu-mgr 2>&1 | head -n 40
        section "fastapi-dls"
        if [[ -f "$DLS_COMPOSE" ]] || dls_installed; then
            check_dls_health "" "" 1 2>&1 || true
        else
            echo "not installed"
        fi
        section "journal vgpud"; journalctl -b -u nvidia-vgpud --no-pager 2>&1 | tail -n 40
        section "journal vgpu-mgr"; journalctl -b -u nvidia-vgpu-mgr --no-pager 2>&1 | tail -n 60
        section "dmesg nvidia";  dmesg 2>/dev/null | grep -iE 'nvidia|nvrm|vfio' | tail -n 60
        section "dkms";          dkms status 2>&1
        section "installer log"; tail -n 60 /var/log/nvidia-installer.log 2>&1
    } >"$out" 2>&1
    log_info "Done. Attach $out to your issue (check it for anything private first)."
    log_hint "Common causes:"
    log_hint "- 'mdevctl types' empty: wrong driver branch for the GPU (Pascal needs 16.x), or vgpu_unlock not loaded."
    log_hint "- 'error getting device from group': the GPU shares an IOMMU group or is bound to vfio-pci."
    log_hint "- Code 43 in Windows: guest driver not from the same vGPU release as the host driver."
}

# Per-VM hookscript that creates the mdev itself so vgpu_params can be set (#8, #19 for native GPUs).
# Based on the idea from https://gist.github.com/Serpentiel/212b576e2b362ce2ca6b063398973ad4
setup_hookscript() {
    have qm || die "qm not found"
    local vmid gpu profile params storage snippet_dir uuid
    vmid="$(ask "VM ID" "")"
    [[ "$vmid" =~ ^[0-9]+$ ]] || die "Invalid VM ID"
    qm config "$vmid" >/dev/null 2>&1 || die "VM $vmid does not exist"
    if qm config "$vmid" | grep_q -E '^hostpci[0-9]+:.*mdev='; then
        log_warn "VM $vmid already has an mdev hostpci entry. Remove it first; the hookscript replaces it."
        ask_yn "Continue anyway?" n || return 0
    fi
    gpu="$(ask "GPU PCI address" "${SELECTED_ADDRS%%,*}")"
    [[ -d "/sys/bus/pci/devices/$gpu" ]] || die "PCI device $gpu not found"
    log_note "Available profiles:"; mdevctl types 2>/dev/null | grep -E '^\s+nvidia-[0-9]+|Name:' | paste - - | head -n 40
    profile="$(ask "mdev profile (e.g. nvidia-259)" "")"
    [[ "$profile" =~ ^nvidia-[0-9]+$ ]] || die "Invalid profile"
    params="$(ask "vgpu_params" "frame_rate_limiter=0")"
    storage="$(ask "Snippet storage" "local")"
    snippet_dir="$(pvesm path "$storage:snippets/x" 2>/dev/null | xargs -r dirname)"
    [[ -n "$snippet_dir" ]] || snippet_dir=/var/lib/vz/snippets
    uuid="$(printf '00000000-0000-0000-0000-%012d' "$vmid")"

    write_file "$snippet_dir/vgpu-$vmid.sh" 0755 <<EOF
#!/bin/bash
# Managed by proxmox-vgpu-installer: creates the vGPU mdev for VM $vmid with custom vgpu_params.
vmid="\$1" phase="\$2"
gpu="$gpu" profile="$profile" uuid="$uuid" params="$params"
case "\$phase" in
  pre-start)
    if [[ ! -e "/sys/bus/mdev/devices/\$uuid" ]]; then
      echo "\$uuid" > "/sys/bus/pci/devices/\$gpu/mdev_supported_types/\$profile/create" || exit 1
    fi
    if [[ -n "\$params" && -e "/sys/bus/mdev/devices/\$uuid/nvidia/vgpu_params" ]]; then
      echo "\$params" > "/sys/bus/mdev/devices/\$uuid/nvidia/vgpu_params" || exit 1
    fi
    ;;
  post-stop)
    [[ -e "/sys/bus/mdev/devices/\$uuid/remove" ]] && echo 1 > "/sys/bus/mdev/devices/\$uuid/remove"
    ;;
esac
exit 0
EOF
    run_or_die "Attaching hookscript to VM $vmid" qm set "$vmid" --hookscript "$storage:snippets/vgpu-$vmid.sh"
    run_or_die "Adding mdev device to VM $vmid" qm set "$vmid" --args "-device vfio-pci,sysfsdev=/sys/bus/mdev/devices/$uuid"
    log_info "VM $vmid will now create its vGPU ($profile, params: ${params:-none}) on start."
    log_hint "Undo: qm set $vmid --delete hookscript,args"
}

MODPROBE_D="${MODPROBE_D:-/etc/modprobe.d}"

# Hand-written 'options vfio-pci ids=...' lines (an old workaround for multiple GPUs) bind every
# card with those ids, also after this installer is removed. Report them; never edit them silently.
report_manual_vfio_ids() {
    local hits
    hits="$(grep -HnE '^[[:space:]]*options[[:space:]]+vfio[-_]pci[[:space:]].*ids=' "$MODPROBE_D"/*.conf 2>/dev/null || true)"
    [[ -n "$hits" ]] || return 0
    log_warn "Found vfio-pci ids= lines that this installer did not write:"
    while IFS= read -r line; do log_hint "  $line"; done <<<"$hits"
    log_hint "They keep binding those devices to vfio-pci. Remove or comment them out if that is no longer"
    log_hint "wanted, then run: update-initramfs -u -k all && reboot"
}

uninstall_all() {
    local initramfs_needed=false
    printf '\n'
    log_info "Remove vGPU installation"
    if have nvidia-uninstall && ask_yn "Remove the NVIDIA host driver?" y; then
        run "Removing NVIDIA driver" nvidia-uninstall -s || log_warn "nvidia-uninstall reported an error"
    fi
    remove_sriov
    if [[ -d "$VGPU_UNLOCK_DIR" ]] && ask_yn "Remove vgpu_unlock-rs?" y; then
        remove_vgpu_unlock
    fi
    if [[ -d "$WORK_DIR" ]] && ask_yn "Remove downloaded drivers and patches in $WORK_DIR?" n; then
        run "Removing $WORK_DIR" rm -rf "$WORK_DIR"
    fi
    if [[ -f "$VFIO_RULES" ]] && ask_yn "Remove the vfio-pci passthrough rules (needed if you removed or swapped a card)?" y; then
        run "Removing passthrough rules" rm -f "$VFIO_RULES"
        run "Reloading udev rules" udevadm control --reload-rules || true
        initramfs_needed=true
    fi
    report_manual_vfio_ids
    if have proxmox-boot-tool && proxmox-boot-tool kernel list 2>/dev/null | grep_q -i pinned \
        && ask_yn "Unpin the kernel?" n; then
        run "Unpinning kernel" proxmox-boot-tool kernel unpin
    fi
    if (dls_installed || [[ -f "$DLS_COMPOSE" ]]) && ask_yn "Remove the licensing server?" n; then
        remove_licensing
    fi
    if [[ "${initramfs_needed:-false}" == true ]]; then
        run "Updating initramfs" update-initramfs -u -k all || log_warn "update-initramfs reported an error"
        log_hint "Reboot so the devices are released from vfio-pci."
    fi
    state_clear
    log_info "Done. IOMMU kernel parameters and VFIO modules were left in place (harmless)."
}
