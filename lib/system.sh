# shellcheck shell=bash
# Host detection and configuration: Proxmox version, APT repos, bootloader,
# IOMMU, VFIO modules, kernel selection and Secure Boot.

PVE_VERSION="" PVE_MAJOR="" DEBIAN_CODENAME="" RUNNING_KERNEL="" CPU_VENDOR="" HOST_ARCH=""

detect_system() {
    have pveversion || die "pveversion not found. This script must run on a Proxmox VE host."
    PVE_VERSION="$(pveversion | sed -n 's|^pve-manager/\([0-9][0-9.]*\).*|\1|p')"
    PVE_MAJOR="${PVE_VERSION%%.*}"
    RUNNING_KERNEL="$(uname -r)"
    # shellcheck disable=SC1091
    DEBIAN_CODENAME="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}")"
    CPU_VENDOR="$(awk -F': ' '/^vendor_id/{print $2; exit}' /proc/cpuinfo 2>/dev/null)"
    HOST_ARCH="$(uname -m)"

    # NVIDIA vGPU host drivers and vgpu_unlock exist only for x86_64. Proxmox VE 9.2+ also runs
    # on ARM64, where only full PCI passthrough (and MIG) are possible.
    if [[ "$HOST_ARCH" != x86_64 && "${ALLOW_NON_X86:-false}" != true ]]; then
        die "This host is $HOST_ARCH. NVIDIA vGPU is only available on x86_64 (amd64) hosts; use PCI passthrough instead."
    fi

    [[ -n "$PVE_MAJOR" ]] || die "Could not determine the Proxmox VE version."
    case "$PVE_MAJOR" in
        7|8|9) ;;
        *)
            if (( PVE_MAJOR > 9 )); then
                log_warn "Proxmox VE $PVE_VERSION is newer than this script was tested with (7-9)."
                log_warn "Continuing using Debian codename '$DEBIAN_CODENAME'. Please report results."
            else
                die "Proxmox VE $PVE_VERSION is not supported (7.x or newer required)."
            fi
            ;;
    esac
}

# ---------------------------------------------------------------------------
# APT repositories (#31: PVE 9 uses deb822 .sources files)
# ---------------------------------------------------------------------------
configure_repositories() {
    local f changed=false
    if ! ask_yn "Switch Proxmox enterprise repositories to no-subscription? (say n if you have a subscription)" y; then
        log_note "Keeping current APT repositories"
        return 0
    fi

    # Classic one-line format (PVE 7/8)
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        if grep -Eq '^[[:space:]]*deb[[:space:]]+https://enterprise\.proxmox\.com' "$f"; then
            if [[ "$DRY_RUN" != true ]]; then
                sed -i -E 's|^([[:space:]]*deb[[:space:]]+https://enterprise\.proxmox\.com.*)$|# \1  # disabled by proxmox-vgpu-installer|' "$f"
            fi
            log_info "Disabled enterprise repository in $f"
            changed=true
        fi
    done

    # deb822 format (PVE 9+)
    for f in /etc/apt/sources.list.d/*.sources; do
        [[ -f "$f" ]] || continue
        if grep -q 'enterprise.proxmox.com' "$f" && ! grep -qi '^Enabled:[[:space:]]*no' "$f"; then
            if [[ "$DRY_RUN" != true ]]; then
                if grep -qi '^Enabled:' "$f"; then
                    sed -i -E 's/^Enabled:.*/Enabled: no/I' "$f"
                else
                    sed -i '1i Enabled: no' "$f"
                fi
            fi
            log_info "Disabled enterprise repository in $f"
            changed=true
        fi
    done

    if (( PVE_MAJOR >= 9 )); then
        if ! grep -rqs 'pve-no-subscription' /etc/apt/sources.list.d/ /etc/apt/sources.list; then
            write_file /etc/apt/sources.list.d/proxmox.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: $DEBIAN_CODENAME
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
            log_info "Added pve-no-subscription repository"
            changed=true
        fi
        if [[ -f /etc/apt/sources.list.d/ceph.sources ]] && grep -q 'enterprise.proxmox.com' /etc/apt/sources.list.d/ceph.sources; then
            local ceph_release
            ceph_release="$(sed -n 's|.*debian/\(ceph-[a-z]*\).*|\1|p' /etc/apt/sources.list.d/ceph.sources | head -n1)"
            if [[ -n "$ceph_release" ]] && ! grep -rqs "$ceph_release.*no-subscription\|no-subscription.*$ceph_release" /etc/apt/sources.list.d/; then
                write_file /etc/apt/sources.list.d/ceph-no-subscription.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/$ceph_release
Suites: $DEBIAN_CODENAME
Components: no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
            fi
        fi
    else
        local repo="deb http://download.proxmox.com/debian/pve $DEBIAN_CODENAME pve-no-subscription"
        if ! grep -rqsF "$repo" /etc/apt/sources.list /etc/apt/sources.list.d/; then
            ensure_line /etc/apt/sources.list.d/pve-no-subscription.list "$repo" || true
            log_info "Added pve-no-subscription repository"
            changed=true
        fi
        local ceph
        for ceph in quincy reef squid; do
            if grep -rqs "enterprise.proxmox.com/debian/ceph-$ceph" /etc/apt/sources.list.d/; then
                ensure_line /etc/apt/sources.list.d/ceph-no-subscription.list \
                    "deb http://download.proxmox.com/debian/ceph-$ceph $DEBIAN_CODENAME no-subscription" || true
            fi
        done
    fi
    [[ "$changed" == true ]] || log_note "Repositories already configured"
}

# ---------------------------------------------------------------------------
# Bootloader / kernel command line (#11: systemd-boot support)
# ---------------------------------------------------------------------------
detect_bootloader() {
    if [[ -f /etc/kernel/cmdline ]] && have proxmox-boot-tool \
        && proxmox-boot-tool status 2>/dev/null | grep_q -i 'systemd-boot'; then
        echo systemd-boot
    elif [[ -f /etc/default/grub ]]; then
        echo grub
    else
        echo unknown
    fi
}

iommu_kernel_params() {
    case "$CPU_VENDOR" in
        GenuineIntel) echo "intel_iommu=on iommu=pt" ;;
        AuthenticAMD) echo "iommu=pt" ;;   # AMD IOMMU is enabled by default
        *) echo "" ;;
    esac
}

# add_kernel_params <param>... - idempotently add to the active bootloader config
add_kernel_params() {
    local bootloader param missing=()
    bootloader="$(detect_bootloader)"
    case "$bootloader" in
        systemd-boot)
            local cmdline
            cmdline="$(head -n1 /etc/kernel/cmdline)"
            for param in "$@"; do
                [[ " $cmdline " == *" $param "* ]] || missing+=("$param")
            done
            if ((${#missing[@]})); then
                printf '%s %s\n' "$cmdline" "${missing[*]}" | write_file /etc/kernel/cmdline
                log_info "Added '${missing[*]}' to /etc/kernel/cmdline (systemd-boot)"
            else
                log_note "Kernel parameters already present in /etc/kernel/cmdline"
            fi
            run_or_die "Refreshing boot entries" proxmox-boot-tool refresh
            ;;
        grub)
            local current
            current="$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/\1/p' /etc/default/grub | tail -n1)"
            for param in "$@"; do
                [[ " $current " == *" $param "* ]] || missing+=("$param")
            done
            if ((${#missing[@]})); then
                if [[ "$DRY_RUN" != true ]]; then
                    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
                        sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"|GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${missing[*]}\"|" /etc/default/grub
                    else
                        printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet %s"\n' "${missing[*]}" >>/etc/default/grub
                    fi
                fi
                log_info "Added '${missing[*]}' to GRUB_CMDLINE_LINUX_DEFAULT"
            else
                log_note "Kernel parameters already present in /etc/default/grub"
            fi
            if have proxmox-boot-tool && proxmox-boot-tool status 2>/dev/null | grep_q -i 'grub'; then
                run_or_die "Refreshing boot entries" proxmox-boot-tool refresh
            else
                run_or_die "Updating GRUB" update-grub
            fi
            ;;
        *)
            log_warn "Unknown bootloader. Add these kernel parameters manually: $*"
            ;;
    esac
}

configure_iommu() {
    local params
    params="$(iommu_kernel_params)"
    if [[ -z "$params" ]]; then
        log_warn "Unknown CPU vendor '$CPU_VENDOR'. Enable IOMMU manually."
        return 0
    fi
    log_info "CPU vendor: $CPU_VENDOR"
    # shellcheck disable=SC2086
    add_kernel_params $params
}

iommu_active() {
    [[ -n "$(ls -A "${IOMMU_CLASS_DIR:-/sys/class/iommu}" 2>/dev/null)" ]]
}

# ---------------------------------------------------------------------------
# Kernel modules (#7: vfio_virqfd only exists before kernel 6.2)
# ---------------------------------------------------------------------------
configure_modules() {
    local modules="vfio vfio_iommu_type1 vfio_pci"
    version_ge "$(kernel_series "$RUNNING_KERNEL")" 6.2 || modules+=" vfio_virqfd"

    write_file /etc/modules-load.d/vfio.conf <<EOF
# Managed by proxmox-vgpu-installer
${modules// /$'\n'}
EOF
    if version_ge "$(kernel_series "$RUNNING_KERNEL")" 6.2 && grep -qx 'vfio_virqfd' /etc/modules 2>/dev/null; then
        [[ "$DRY_RUN" == true ]] || sed -i 's/^vfio_virqfd$/# vfio_virqfd  # merged into vfio since kernel 6.2/' /etc/modules
        log_info "Commented out obsolete vfio_virqfd in /etc/modules"
    fi

    write_file /etc/modprobe.d/blacklist-nouveau.conf <<'EOF'
# Managed by proxmox-vgpu-installer
blacklist nouveau
options nouveau modeset=0
# nova (nova_core/nova_drm) is the new open NVIDIA driver in kernel 7.x
blacklist nova
blacklist nova_core
blacklist nova_drm
EOF
    log_info "VFIO modules configured; nouveau and nova blacklisted"
}

# ---------------------------------------------------------------------------
# Kernel compatibility (#6, #21, #28, #31)
# ---------------------------------------------------------------------------
kernel_pkg_prefix() {
    if (( PVE_MAJOR >= 8 )); then echo proxmox; else echo pve; fi
}

# installed_or_available_kernels <max_series> -> versions like 6.14.11-4-pve, newest first
candidate_kernels() {
    local max="$1" prefix
    prefix="$(kernel_pkg_prefix)"
    {
        apt-cache pkgnames "$prefix-kernel-" 2>/dev/null
        dpkg-query -W -f='${Package}\n' "$prefix-kernel-*" 2>/dev/null
    } | sed -n -E "s/^$prefix-kernel-([0-9]+\.[0-9]+\.[0-9]+-[0-9]+-pve)(-signed)?$/\1/p" \
      | sort -uV -r \
      | while read -r v; do
            version_ge "$max" "$(kernel_series "$v")" && echo "$v"
        done
}

ensure_headers_for() {
    local kver="$1" prefix
    prefix="$(kernel_pkg_prefix)"
    [[ -d "/lib/modules/$kver/build" ]] && return 0
    ensure_packages "$prefix-headers-$kver"
}

# ensure_kernel_for_branch <max_series>
# Returns 0 if the running kernel is fine, 2 if a reboot into a pinned kernel is required.
ensure_kernel_for_branch() {
    local max="$1" running_series target prefix
    running_series="$(kernel_series "$RUNNING_KERNEL")"
    prefix="$(kernel_pkg_prefix)"

    if [[ -z "$max" ]]; then
        log_warn "No known kernel limit for this driver release; using running kernel $RUNNING_KERNEL."
        ensure_headers_for "$RUNNING_KERNEL"
        return 0
    fi
    if version_ge "$max" "$running_series"; then
        log_info "Running kernel $RUNNING_KERNEL is compatible (driver supports up to $max)"
        ensure_headers_for "$RUNNING_KERNEL"
        return 0
    fi
    if [[ "${SKIP_KERNEL_CHECK:-false}" == true ]]; then
        log_warn "Kernel $RUNNING_KERNEL is newer than $max; continuing because of --skip-kernel-check"
        ensure_headers_for "$RUNNING_KERNEL"
        return 0
    fi

    log_warn "Kernel $RUNNING_KERNEL is newer than this driver supports (max $max)."
    if zfs_blocks_kernel "$max"; then
        zfs_explain_block "$max"
        die "A kernel <= $max cannot import this ZFS root pool. Choose a driver release that supports kernel $running_series."
    fi
    run "Refreshing package lists" apt-get update || true
    target="$(candidate_kernels "$max" | head -n1)"
    if [[ -z "$target" ]]; then
        die "No Proxmox kernel <= $max is available. Pick a newer driver release or use --skip-kernel-check."
    fi
    zfs_downgrade_warning "$target"
    ask_yn "Install and pin kernel $target?" y || die "A compatible kernel is required. Aborting."

    local pkgs=("$prefix-headers-$target")
    if secure_boot_enabled && apt-cache show "$prefix-kernel-$target-signed" >/dev/null 2>&1; then
        pkgs+=("$prefix-kernel-$target-signed")
    else
        pkgs+=("$prefix-kernel-$target")
    fi
    ensure_packages "${pkgs[@]}"
    run_or_die "Pinning kernel $target" proxmox-boot-tool kernel pin "$target"
    log_note "Unpin later with: proxmox-boot-tool kernel unpin"
    return 2
}

# OpenZFS 2.4 (Proxmox kernel 7.0+, PVE 9.2+) introduced pool features that the ZFS modules of
# kernel 6.x cannot read. A root pool with such a feature enabled or active cannot be booted
# with an older kernel: the system drops to the initramfs shell. Extend this list as needed.
# New pool features introduced in OpenZFS 2.4 (checked against zfs-2.4.0 through
# zfs-2.4.5: module/zcommon/zfeature_common.c and man/man7/zpool-features.7).
# block_cloning_endian and physical_rewrite are read-only compatible; dynamic_gang_header
# is not and is only enabled explicitly, but breaks older kernels just the same.
ZFS_24_FEATURES="block_cloning_endian dynamic_gang_header physical_rewrite"
ZFS_24_KERNEL=7.0

root_zfs_pool() {
    have zpool || return 1
    findmnt -n -o FSTYPE / 2>/dev/null | grep_q -x zfs || return 1
    findmnt -n -o SOURCE / | cut -d/ -f1
}

# zfs_blocks_kernel <series> - true if the root pool cannot be imported by that kernel series
zfs_blocks_kernel() {
    local series="$1" pool feature
    version_ge "$series" "$ZFS_24_KERNEL" && return 1
    pool="$(root_zfs_pool)" || return 1
    for feature in $ZFS_24_FEATURES; do
        zpool get -H -o value "feature@$feature" "$pool" 2>/dev/null | grep_q -E '^(enabled|active)$' && return 0
    done
    return 1
}

zfs_explain_block() {
    log_error "Root pool '$(root_zfs_pool)' uses OpenZFS 2.4 features ($ZFS_24_FEATURES)."
    log_error "Kernel $1 ships an older ZFS and would fail to boot (initramfs shell)."
    log_hint "Pool features cannot be disabled again. Options: pick a driver release that supports your"
    log_hint "current kernel, or reinstall from a PVE 9.1 ISO without upgrading the pool. See docs/TROUBLESHOOTING.md."
}

# Booting an older kernel can fail if the root pool uses newer OpenZFS features.
zfs_downgrade_warning() {
    local target="$1"
    have zpool || return 0
    findmnt -n -o FSTYPE / 2>/dev/null | grep_q zfs || return 0
    local root_pool
    root_pool="$(findmnt -n -o SOURCE / | cut -d/ -f1)"
    log_warn "Root filesystem is on ZFS pool '$root_pool'."
    log_warn "If you ran 'zpool upgrade' after installing newer kernels, kernel $target may not be able to import it."
    log_hint "Check with: zpool get all $root_pool | grep feature@ | grep active"
}

# ---------------------------------------------------------------------------
# Secure Boot (#9)
# ---------------------------------------------------------------------------
MOK_KEY=/var/lib/dkms/mok.key
MOK_CERT=/var/lib/dkms/mok.pub

secure_boot_enabled() {
    have mokutil && mokutil --sb-state 2>/dev/null | grep_q -i 'SecureBoot enabled'
}

# Keep a root-only copy of the module signing key and certificate before they are used or
# replaced. Only the two MOK files are copied, not the whole /var/lib/dkms tree.
backup_secure_boot_keys() {
    local backup_root="${MOK_BACKUP_DIR:-$STATE_DIR/mok-backup}" hash dest
    if [[ ! -f "$MOK_KEY" || ! -f "$MOK_CERT" ]]; then
        log_warn "No Secure Boot module signing key and certificate found to back up."
        return 1
    fi
    hash="$(sha256sum "$MOK_CERT" | awk '{print $1}')"
    dest="$backup_root/$hash"
    if [[ -f "$dest/mok.key" && -f "$dest/mok.pub" ]] \
        && cmp -s "$MOK_KEY" "$dest/mok.key" && cmp -s "$MOK_CERT" "$dest/mok.pub"; then
        log_note "Secure Boot key backup already present in $dest"
        return 0
    fi
    if [[ "$DRY_RUN" == true ]]; then
        log_note "[dry-run] would back up $MOK_KEY and $MOK_CERT to $dest"
        return 0
    fi
    mkdir -p "$backup_root"
    chmod 700 "$backup_root"
    mkdir -p "$dest"
    chmod 700 "$dest"
    install -m 0600 "$MOK_KEY" "$dest/mok.key"
    install -m 0644 "$MOK_CERT" "$dest/mok.pub"
    log_info "Backed up Secure Boot signing key and certificate to $dest"
}

# Prepare a module signing key and enroll it. Returns 2 if a reboot is needed for enrollment.
setup_secure_boot() {
    secure_boot_enabled || return 0
    log_warn "Secure Boot is enabled. Kernel modules must be signed with an enrolled key."
    ensure_packages mokutil openssl dkms
    # Signed boot chain as recommended by the Proxmox wiki (GRUB installs only)
    if [[ "$(detect_bootloader)" == grub ]]; then ensure_packages shim-signed grub-efi-amd64-signed; fi
    if [[ -f "$MOK_KEY" && -f "$MOK_CERT" ]]; then
        backup_secure_boot_keys || log_warn "Could not back up the existing Secure Boot key; continuing carefully."
    fi
    if [[ ! -f "$MOK_KEY" || ! -f "$MOK_CERT" ]]; then
        if [[ "$DRY_RUN" != true ]]; then
            mkdir -p "$(dirname "$MOK_KEY")"
            openssl req -new -x509 -nodes -days 36500 -subj "/CN=$(hostname) vGPU module signing/" \
                -newkey rsa:2048 -keyout "$MOK_KEY" -outform DER -out "$MOK_CERT" >>"$LOG_FILE" 2>&1 \
                || die "Could not create a module signing key"
            chmod 600 "$MOK_KEY"
        fi
        log_info "Created module signing key $MOK_CERT"
    fi
    if mokutil --test-key "$MOK_CERT" 2>/dev/null | grep_q -i 'already enrolled'; then
        log_info "Module signing key is enrolled"
        return 0
    fi
    log_note "You will now choose a one-time password. After the reboot the blue MOK manager appears:"
    log_hint "Enroll MOK -> Continue -> Yes -> enter that password -> Reboot. It times out after ~10 s."
    if [[ "$DRY_RUN" != true ]]; then
        mokutil --import "$MOK_CERT" || die "mokutil --import failed"
    fi
    return 2
}

secure_boot_installer_args() {
    secure_boot_enabled || return 0
    [[ -f "$MOK_KEY" && -f "$MOK_CERT" ]] || die "Secure Boot is enabled but no signing key exists. Run step 1 again."
    # The NVIDIA installer expects a PEM/DER certificate; DER works.
    printf '%s\n' "--module-signing-secret-key=$MOK_KEY" "--module-signing-public-key=$MOK_CERT"
}

# Remove only old Proxmox kernel/header/module packages that apt-get autoremove reports as
# unused. The running kernel and a pinned kernel are always preserved. Default answer is no.
cleanup_old_kernels() {
    local sim pinned="" pkg
    local -a proposed=() candidates=()
    sim="$(LC_ALL=C apt-get -s autoremove 2>/dev/null || true)"
    mapfile -t proposed < <(awk '/^Remv / {print $2}' <<<"$sim" | grep -E '^(proxmox|pve)-(kernel|headers|modules)' || true)
    if have proxmox-boot-tool; then
        pinned="$(proxmox-boot-tool kernel list 2>/dev/null | awk '/^Pinned kernel:/{getline; print $1}' | head -n1 || true)"
    fi
    for pkg in "${proposed[@]}"; do
        [[ -n "$pkg" ]] || continue
        if [[ "$pkg" == *"$RUNNING_KERNEL"* ]]; then
            log_note "Keeping running kernel package $pkg"
            continue
        fi
        if [[ -n "$pinned" && "$pkg" == *"$pinned"* ]]; then
            log_note "Keeping pinned kernel package $pkg"
            continue
        fi
        candidates+=("$pkg")
    done
    if ((${#candidates[@]} == 0)); then
        log_info "No removable old Proxmox kernel packages reported by apt-get autoremove."
        return 0
    fi
    log_warn "The following old kernel packages would be purged:"
    printf '    %s\n' "${candidates[@]}"
    if [[ "$DRY_RUN" == true ]]; then
        log_note "[dry-run] would purge the packages listed above"
        return 0
    fi
    ask_yn "Purge these packages with apt-get purge?" n || {
        log_note "Kernel cleanup skipped."
        return 0
    }
    run_or_die "Removing old kernel packages" env DEBIAN_FRONTEND=noninteractive apt-get purge -y -- "${candidates[@]}"
    log_info "Old kernel packages removed."
}
