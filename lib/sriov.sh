# shellcheck shell=bash
# SR-IOV for Ampere and newer GPUs (A-series, L-series, H-series, RTX PRO Blackwell).
#
# On these GPUs vGPU types live on SR-IOV virtual functions (VFs), which NVIDIA's
# sriov-manage creates. The VFs are lost on reboot, so a boot-time service is needed.
# Preferred: Proxmox's own pve-nvidia-sriov@.service from pve-nvidia-vgpu-helper (PVE 8.3+).
# Fallback: an equivalent unit written by this script.

PCI_SYSFS="${PCI_SYSFS:-/sys/bus/pci/devices}"
SRIOV_MANAGE="${SRIOV_MANAGE:-/usr/lib/nvidia/sriov-manage}"
SRIOV_FALLBACK_UNIT=/etc/systemd/system/nvidia-vgpu-sriov.service
NEEDS_SRIOV=false

# chip_needs_sriov <chip> - Ampere (GA), Ada (AD), Hopper (GH), Blackwell (GB) and later
chip_needs_sriov() {
    [[ "${1^^}" =~ ^(GA|AD|GH|GB) ]]
}

# A PCI address is an SR-IOV virtual function if sysfs links it to a physical function.
is_virtual_function() {
    [[ -e "$PCI_SYSFS/$1/physfn" ]]
}

# Decide from the selected GPUs whether SR-IOV must be enabled (native mode only).
determine_sriov() {
    NEEDS_SRIOV=false
    [[ "$VGPU_SUPPORT" == Native ]] || return 0
    local i
    for i in "${SELECTED[@]}"; do
        chip_needs_sriov "${GPU_CHIP[$i]}" && NEEDS_SRIOV=true
    done
    if [[ "$NEEDS_SRIOV" == true ]]; then
        log_note "These GPUs use SR-IOV: vGPUs are created on virtual functions, enabled at every boot."
        log_hint "Make sure SR-IOV and 'Above 4G decoding' are enabled in the BIOS/UEFI."
    fi
}

# Install Proxmox's helper package when the repository offers it (PVE 8.3+ / 9).
ensure_vgpu_helper() {
    if dpkg -s pve-nvidia-vgpu-helper >/dev/null 2>&1; then
        return 0
    fi
    if apt-cache show pve-nvidia-vgpu-helper >/dev/null 2>&1; then
        ensure_packages pve-nvidia-vgpu-helper
    else
        log_note "pve-nvidia-vgpu-helper is not available on this Proxmox version; using a built-in SR-IOV service."
    fi
}

sriov_unit_available() {
    [[ "$DRY_RUN" == true ]] && return 1
    systemctl list-unit-files 'pve-nvidia-sriov@.service' 2>/dev/null | grep_q 'pve-nvidia-sriov@'
}

# enable_sriov - call after the driver is installed (sriov-manage ships with it)
enable_sriov() {
    [[ "$NEEDS_SRIOV" == true ]] || return 0
    if sriov_unit_available; then
        run "Enabling SR-IOV at boot (pve-nvidia-sriov@ALL)" systemctl enable --now pve-nvidia-sriov@ALL.service \
            || log_warn "pve-nvidia-sriov@ALL failed; see: journalctl -u pve-nvidia-sriov@ALL"
        state_set SRIOV_UNIT pve-nvidia-sriov@ALL.service
        return 0
    fi
    write_file "$SRIOV_FALLBACK_UNIT" <<EOF
# Managed by proxmox-vgpu-installer: create NVIDIA SR-IOV virtual functions at boot
[Unit]
Description=Enable SR-IOV virtual functions on NVIDIA vGPU cards
After=nvidia-vgpud.service
Before=nvidia-vgpu-mgr.service pve-guests.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SRIOV_MANAGE -e ALL

[Install]
WantedBy=multi-user.target
EOF
    run "Reloading systemd" systemctl daemon-reload || true
    run "Enabling SR-IOV at boot" systemctl enable --now "$(basename "$SRIOV_FALLBACK_UNIT")" \
        || log_warn "Enabling SR-IOV failed; run '$SRIOV_MANAGE -e ALL' manually after a reboot."
    state_set SRIOV_UNIT "$(basename "$SRIOV_FALLBACK_UNIT")"
}

# Count virtual functions per selected GPU (for verification output)
report_sriov() {
    [[ "$NEEDS_SRIOV" == true && "$DRY_RUN" != true ]] || return 0
    local addr n
    for addr in ${SELECTED_ADDRS//,/ }; do
        n="$(cat "$PCI_SYSFS/$addr/sriov_numvfs" 2>/dev/null || echo 0)"
        if (( n > 0 )); then
            log_info "$addr: $n SR-IOV virtual functions"
        else
            log_warn "$addr: no virtual functions yet. Reboot, then check: lspci -d 10de:"
        fi
    done
}

remove_sriov() {
    local unit
    unit="$(state_get SRIOV_UNIT)"
    [[ -n "$unit" ]] || return 0
    run "Disabling $unit" systemctl disable --now "$unit" || true
    [[ "$unit" == "$(basename "$SRIOV_FALLBACK_UNIT")" ]] && run "Removing $unit" rm -f "$SRIOV_FALLBACK_UNIT"
    return 0
}
