# shellcheck shell=bash disable=SC2034
# Driver catalog, download, verification, patching, installation and services.

CATALOG_FILES=("$SCRIPT_DIR/data/drivers.local.tsv" "$SCRIPT_DIR/data/drivers.tsv")
VGPU_PROXMOX_REPO="${VGPU_PROXMOX_REPO:-https://gitlab.com/polloloco/vgpu-proxmox.git}"
: "${WORK_DIR:=$STATE_DIR/work}"
PATCH_DIR="$WORK_DIR/vgpu-proxmox"

# Catalog fields (filled by catalog_get)
C_BRANCH="" C_HOST="" C_MAXK="" C_MD5="" C_URL="" C_GUEST_LINUX="" C_GUEST_WIN="" C_NOTES="" C_SHA256=""

catalog_lines() {
    local f
    for f in "${CATALOG_FILES[@]}"; do
        [[ -f "$f" ]] && grep -vE '^[[:space:]]*(#|$)' "$f"
    done | awk -F'|' '!seen[$1]++'
}

catalog_branches() { catalog_lines | cut -d'|' -f1; }

catalog_major_branches() {
    catalog_branches | cut -d. -f1 | sort -un -r | paste -sd';' -
}

# catalog_get <branch> - sets C_* ; returns 1 if unknown
catalog_get() {
    local line
    line="$(catalog_lines | awk -F'|' -v b="$1" '("v" $1) == ("v" b) { print; exit }')"
    [[ -n "$line" ]] || return 1
    C_SHA256=""
    IFS='|' read -r C_BRANCH C_HOST C_MAXK C_MD5 C_URL C_GUEST_LINUX C_GUEST_WIN C_NOTES C_SHA256 <<<"$line"
}

catalog_branch_for_host() {
    catalog_lines | awk -F'|' -v h="$1" '$2 == h { print $1; exit }'
}

# host driver major version -> vGPU branch major (future releases fall back to the catalog)
branch_major_for_host() {
    local host_major="${1%%.*}" b
    b="$(catalog_branch_for_host "$1")"
    if [[ -n "$b" ]]; then echo "${b%%.*}"; return; fi
    b="$(catalog_lines | awk -F'|' -v m="$host_major" 'index($2, m".") == 1 { split($1, a, "."); print a[1]; exit }')"
    [[ -n "$b" ]] && echo "$b"
}

host_version_from_filename() {
    local name
    name="$(basename "$1")"
    [[ "$name" =~ NVIDIA-Linux-x86_64-([0-9]+\.[0-9]+(\.[0-9]+)?)-vgpu-kvm(-custom)?\.run$ ]] || return 1
    echo "${BASH_REMATCH[1]}"
}

host_filename() { echo "NVIDIA-Linux-x86_64-$1-vgpu-kvm.run"; }

# Filename from a URL: strip query/fragment, decode %XX (fixes missing extract_filename_from_url)
filename_from_url() {
    local url="$1" name
    name="${url%%[\?#]*}"
    name="${name##*/}"
    name="$(printf '%b' "${name//%/\\x}")"
    [[ -n "$name" ]] || return 1
    echo "$name"
}

# ---------------------------------------------------------------------------
# vgpu_unlock patches (polloloco/vgpu-proxmox)
# ---------------------------------------------------------------------------
fetch_patches() {
    ensure_packages git
    if [[ -d "$PATCH_DIR/.git" ]]; then
        run "Updating vgpu-proxmox patches" git -C "$PATCH_DIR" pull --ff-only || log_warn "Could not update patches; using local copy"
    else
        [[ "$DRY_RUN" == true ]] || { rm -rf "$PATCH_DIR"; mkdir -p "$WORK_DIR"; }
        run_or_die "Downloading vgpu-proxmox patches" git clone --depth 1 "$VGPU_PROXMOX_REPO" "$PATCH_DIR"
    fi
}

patch_for_host() {
    local p="$PATCH_DIR/$1.patch"
    [[ -f "$p" ]] && echo "$p"
}

# ---------------------------------------------------------------------------
# Selection
# ---------------------------------------------------------------------------
# is_branch_allowed <branch> - checks GPU support and (for unlock) patch availability
branch_unusable_reason() {
    local branch="$1" major="${1%%.*}"
    catalog_get "$branch" || { echo "unknown release"; return; }
    if [[ -n "$SUPPORTED_BRANCHES" && ";$SUPPORTED_BRANCHES;" != *";$major;"* ]]; then
        echo "not supported by the selected GPU(s)"; return
    fi
    if [[ "$VGPU_SUPPORT" == Yes && -d "$PATCH_DIR" && -z "$(patch_for_host "$C_HOST")" ]]; then
        echo "no vgpu_unlock patch available"; return
    fi
    if [[ -n "$C_MAXK" ]] && ! version_ge "$C_MAXK" "$(kernel_series "$RUNNING_KERNEL")"; then
        if zfs_blocks_kernel "$C_MAXK"; then
            echo "needs kernel $C_MAXK, impossible with this ZFS 2.4 root pool"; return
        fi
        echo "kernel pin to $C_MAXK required"; return
    fi
}

# choose_driver_branch -> sets DRIVER_BRANCH
choose_driver_branch() {
    local branch reason options=() labels=() default="" i
    if [[ -n "${DRIVER_BRANCH:-}" ]]; then
        catalog_get "$DRIVER_BRANCH" || die "Unknown driver release '$DRIVER_BRANCH'. See data/drivers.tsv."
        reason="$(branch_unusable_reason "$DRIVER_BRANCH")"
        if [[ -n "$reason" && "$reason" != kernel* ]]; then
            [[ -n "${FORCE_SUPPORT:-}" ]] || die "Driver $DRIVER_BRANCH: $reason (use --force-support to override)."
            log_warn "Driver $DRIVER_BRANCH: $reason (forced)"
        fi
        return 0
    fi

    while read -r branch; do
        reason="$(branch_unusable_reason "$branch")"
        case "$reason" in
            "unknown release"|"not supported by the selected GPU(s)") continue ;;
        esac
        [[ "$reason" == "no vgpu_unlock patch available" || "$reason" == *"ZFS 2.4"* ]] && continue
        catalog_get "$branch"
        options+=("$branch")
        labels+=("$(printf '%-6s %-12s %s%s' "$branch" "($C_HOST)" "${reason:+[$reason] }" "${C_NOTES}")")
        [[ -z "$default" && -z "$reason" ]] && default="$branch"
    done < <(catalog_branches)
    ((${#options[@]})) || die "No driver release in data/drivers.tsv matches your GPU (${SUPPORTED_BRANCHES:-?})."
    [[ -n "$default" ]] || default="${options[0]}"

    printf '\n'
    log_info "Available vGPU driver releases for your GPU and kernel $RUNNING_KERNEL:"
    for i in "${!options[@]}"; do
        printf '    %2d) %s\n' "$((i + 1))" "${labels[$i]}"
    done
    local def_idx=1
    for i in "${!options[@]}"; do [[ "${options[$i]}" == "$default" ]] && def_idx=$((i + 1)); done
    local answer
    answer="$(ask "Select driver release" "$def_idx")"
    if ! [[ "$answer" =~ ^[0-9]+$ ]] || (( answer < 1 || answer > ${#options[@]} )); then
        die "Invalid choice '$answer'."
    fi
    DRIVER_BRANCH="${options[$((answer - 1))]}"
    catalog_get "$DRIVER_BRANCH"
    log_info "Selected vGPU $DRIVER_BRANCH (host driver $C_HOST)"
}

# ---------------------------------------------------------------------------
# Obtaining the .run file
# ---------------------------------------------------------------------------
DRIVER_FILE=""

extract_zip_driver() {
    local zip="$1" dest
    ensure_packages unzip
    dest="$WORK_DIR/extract-$(basename "$zip" .zip)"
    [[ "$DRY_RUN" == true ]] && { DRIVER_FILE="$dest/$(host_filename "${C_HOST:-0}")"; return 0; }
    rm -rf "$dest"; mkdir -p "$dest"
    unzip -q -o "$zip" -d "$dest" || die "Could not extract $zip"
    DRIVER_FILE="$(find "$dest" -type f -name 'NVIDIA-Linux-x86_64-*-vgpu-kvm.run' ! -name '*-custom.run' -print -quit)"
    [[ -n "$DRIVER_FILE" ]] || die "No NVIDIA-Linux-x86_64-*-vgpu-kvm.run found inside $zip"
}

download_url() {
    local url="$1" out="$2"
    if [[ "$url" == *mega.nz* ]]; then
        ensure_packages megatools   # fixes #18
        ( cd "$(dirname "$out")" && run_or_die "Downloading $(basename "$out") from mega.nz" megadl --path . "$url" ) || exit 1
    else
        ensure_packages curl
        run_or_die "Downloading $(basename "$out")" curl -fL --retry 3 -o "$out" "$url"
    fi
}

# obtain_driver -> sets DRIVER_FILE, DRIVER_BRANCH, C_*
obtain_driver() {
    mkdir -p "$WORK_DIR" 2>/dev/null || true
    local host branch

    if [[ -n "${DRIVER_PATH:-}" ]]; then
        [[ -f "$DRIVER_PATH" ]] || die "Driver file not found: $DRIVER_PATH"
        DRIVER_FILE="$(readlink -f "$DRIVER_PATH")"
        [[ "$DRIVER_FILE" == *.zip ]] && extract_zip_driver "$DRIVER_FILE"
    elif [[ -n "${DRIVER_URL:-}" ]]; then
        local name
        name="$(filename_from_url "$DRIVER_URL")" || die "Cannot derive a filename from $DRIVER_URL"
        [[ "$name" == *.run || "$name" == *.zip ]] || name="driver-download.run"
        download_url "$DRIVER_URL" "$WORK_DIR/$name"
        DRIVER_FILE="$WORK_DIR/$name"
        [[ "$DRIVER_FILE" == *.zip ]] && extract_zip_driver "$DRIVER_FILE"
    fi

    if [[ -n "$DRIVER_FILE" ]]; then
        host="$(host_version_from_filename "$DRIVER_FILE")" \
            || die "Unrecognised file name $(basename "$DRIVER_FILE"). Expected NVIDIA-Linux-x86_64-<version>-vgpu-kvm.run"
        # Multiple releases may share the same host binary.
        if [[ -n "${DRIVER_BRANCH:-}" ]] && catalog_get "$DRIVER_BRANCH" && [[ "$C_HOST" == "$host" ]]; then
            branch="$DRIVER_BRANCH"
        else
            branch="$(catalog_branch_for_host "$host")"
        fi
        if [[ -n "$branch" ]]; then
            DRIVER_BRANCH="$branch"; catalog_get "$branch"
        else
            local major
            major="$(branch_major_for_host "$host")"
            log_warn "Host driver $host is not in data/drivers.tsv; treating it as vGPU ${major:-?}.x without kernel/checksum data."
            DRIVER_BRANCH="${major:-0}.x" C_BRANCH="$DRIVER_BRANCH" C_HOST="$host" C_MAXK="" C_MD5="" C_URL="" C_GUEST_LINUX="" C_GUEST_WIN="" C_NOTES=""
        fi
        # Refuse a driver generation the GPU does not support (#25, #31: Pascal on 17+ gives no mdev types)
        local file_major="${DRIVER_BRANCH%%.*}"
        if [[ -n "$SUPPORTED_BRANCHES" && "$file_major" != 0 && ";$SUPPORTED_BRANCHES;" != *";$file_major;"* ]]; then
            if [[ -n "${FORCE_SUPPORT:-}" ]]; then
                log_warn "vGPU $DRIVER_BRANCH is not listed for the selected GPU (forced)."
            else
                die "vGPU $DRIVER_BRANCH does not support the selected GPU (supported branches: ${SUPPORTED_BRANCHES//;/, }). Use --force-support to override."
            fi
        fi
        log_info "Using driver file $DRIVER_FILE (vGPU $DRIVER_BRANCH, host $C_HOST)"
    else
        catalog_get "$DRIVER_BRANCH" || die "Unknown driver release $DRIVER_BRANCH"
        local file
        file="$(host_filename "$C_HOST")"
        local candidate
        for candidate in "$WORK_DIR/$file" "$SCRIPT_DIR/$file" "$PWD/$file"; do
            [[ -f "$candidate" ]] || continue
            if ! trusted_file "$candidate"; then
                log_warn "Ignoring $candidate: it must be owned by root and not writable by group or others."
                continue
            fi
            DRIVER_FILE="$candidate"; DRIVER_AUTO_FOUND=true; break
        done
        if [[ -z "$DRIVER_FILE" && "${MIRROR_MODE:-false}" == true ]]; then
            local spec url kind mirror_name saved expected_sha="${DRIVER_SHA256:-${C_SHA256:-}}"
            if [[ -z "$expected_sha" ]]; then
                die "Refusing mirror download for vGPU $DRIVER_BRANCH: no pinned SHA256. Add a 64-hex sha256 value in the 9th column of data/drivers.tsv (or drivers.local.tsv), or pass --sha256 <hash>."
            fi
            expected_sha="${expected_sha,,}"
            [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || die "Invalid SHA256 '$expected_sha' for mirror download of vGPU $DRIVER_BRANCH (expected 64 hex characters)."
            spec="$(mirror_resolve_host "$DRIVER_BRANCH" "$C_HOST" || true)"
            if [[ -z "$spec" ]]; then
                die "No original host driver for vGPU $DRIVER_BRANCH ($C_HOST) found on the unofficial mirror. Use --file/--url or the NVIDIA portal."
            fi
            IFS='|' read -r url kind mirror_name <<<"$spec"
            if [[ "$kind" == zip ]]; then
                saved="$WORK_DIR/${mirror_name:-NVIDIA-GRID-Linux-KVM-${C_HOST}.zip}"
            else
                saved="$WORK_DIR/$file"
            fi
            if [[ "$kind" == zip ]]; then
                mirror_download_asset "$url" "$saved" zip || die "Could not download $mirror_name from the unofficial mirror. Download it manually from the NVIDIA portal and pass --file."
                DRIVER_FILE="$saved"
                DRIVER_AUTO_FOUND=true
                extract_zip_driver "$DRIVER_FILE"
                if [[ "$DRY_RUN" != true ]]; then
                    verify_sha256_file "$DRIVER_FILE" "$expected_sha" || die "Refusing extracted host driver from $mirror_name: SHA256 does not match the pinned value."
                fi
            else
                mirror_download_asset "$url" "$saved" run "$expected_sha" || die "Could not download or verify $mirror_name from the unofficial mirror. Download it manually from the NVIDIA portal and pass --file."
                DRIVER_FILE="$saved"
                DRIVER_AUTO_FOUND=true
            fi
        fi
        if [[ -z "$DRIVER_FILE" ]]; then
            if [[ -z "$C_URL" ]]; then
                log_error "No download location known for vGPU $DRIVER_BRANCH ($file)."
                log_hint "Download it from the NVIDIA Licensing Portal (https://ui.licensing.nvidia.com, a free"
                log_hint "evaluation is available), then re-run:  $0 --step 2 --file /path/to/$file"
                log_hint "Zip archives from the portal are accepted too."
                exit 1
            fi
            download_url "$C_URL" "$WORK_DIR/$file"
            DRIVER_FILE="$WORK_DIR/$file"
        else
            log_info "Found existing $DRIVER_FILE"
        fi
    fi
    verify_driver
}

# trusted_file <path>: owned by root and not writable by group or others, so no other
# local user can swap the file that is executed as root.
trusted_file() {
    local owner mode
    read -r owner mode < <(stat -c '%u %a' "$1" 2>/dev/null) || return 1
    [[ "$owner" == 0 ]] || return 1
    (( (8#$mode & 8#022) == 0 ))
}

verify_driver() {
    [[ "$DRY_RUN" == true ]] && return 0
    [[ -f "$DRIVER_FILE" ]] || die "Driver file $DRIVER_FILE missing"
    if [[ -n "${DRIVER_SHA256:-}" ]]; then
        verify_sha256_file "$DRIVER_FILE" "$DRIVER_SHA256" || die "SHA256 verification failed for $DRIVER_FILE"
        log_info "SHA256 checksum verified"
    elif [[ -n "${C_SHA256:-}" ]]; then
        verify_sha256_file "$DRIVER_FILE" "$C_SHA256" || die "SHA256 verification failed for $DRIVER_FILE"
        log_info "SHA256 checksum verified"
    elif [[ -n "$C_MD5" ]]; then
        local sum
        sum="$(md5sum "$DRIVER_FILE" | awk '{print $1}')"
        if [[ "$sum" != "$C_MD5" ]]; then
            log_error "MD5 checksum mismatch: expected $C_MD5, got $sum"
            # A file the installer found on its own is never run with a wrong checksum.
            [[ "${DRIVER_AUTO_FOUND:-false}" == true ]] && die "Delete $DRIVER_FILE or pass it explicitly with --file."
            ask_yn "Continue with this file anyway?" n || exit 1
        else
            log_info "MD5 checksum verified"
        fi
    else
        log_note "No checksum known for this release; skipping verification (use --sha256 to verify)"
    fi
}

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------
installer_supports() {
    "$1" --advanced-options 2>/dev/null | grep_q -- "$2"
}

install_driver() {
    local runfile="$DRIVER_FILE" args=(--dkms -s) sb_args=()
    [[ "$DRY_RUN" == true ]] || chmod +x "$runfile"

    if [[ "$VGPU_SUPPORT" == Yes ]]; then
        [[ -d "$PATCH_DIR" ]] || fetch_patches
        local patch
        patch="$(patch_for_host "$C_HOST")"
        [[ -n "$patch" || "$DRY_RUN" == true ]] || die "No vgpu_unlock patch for host driver $C_HOST in $PATCH_DIR. Choose another release."
        local custom="${runfile%.run}-custom.run"
        [[ "$DRY_RUN" == true ]] || rm -f "$custom"
        ( cd "$(dirname "$runfile")" && run_or_die "Patching driver with $(basename "${patch:-<patch>}")" \
            sh "$runfile" --apply-patch "${patch:-$PATCH_DIR/$C_HOST.patch}" ) || exit 1
        [[ "$DRY_RUN" == true || -f "$custom" ]] || die "Patched installer $custom was not created"
        runfile="$custom"
    fi

    # Proprietary kernel modules are required for vGPU; only pass -m when the installer knows it.
    if [[ "$DRY_RUN" == true ]] || installer_supports "$runfile" 'kernel-module-type'; then
        args+=(-m=kernel)
    fi
    mapfile -t sb_args < <(secure_boot_installer_args)
    args+=("${sb_args[@]}")

    if have nvidia-uninstall; then
        run "Removing previously installed NVIDIA driver" nvidia-uninstall -s || true
    fi
    run_or_die "Installing NVIDIA vGPU host driver $C_HOST (this takes a while)" "$runfile" "${args[@]}"
    log_hint "Installer log: /var/log/nvidia-installer.log"
    state_set INSTALLED_HOST_VERSION "$C_HOST"
}

# nvidia-vgpud is optional on newer releases. The manager is required.
enable_services() {
    local unit
    run_or_die "Reloading systemd" systemctl daemon-reload
    for unit in nvidia-vgpud.service nvidia-vgpu-mgr.service; do
        if [[ "$DRY_RUN" != true ]] && ! systemctl list-unit-files "$unit" 2>/dev/null | grep_q -F "$unit "; then
            [[ "$unit" == nvidia-vgpud.service ]] && continue
            die "Missing $unit. Check /var/log/nvidia-installer.log and the NVIDIA host driver."
        fi
        run_or_die "Enabling $unit" systemctl enable --now "$unit"
    done
}

verify_installation() {
    local out profiles count
    [[ "$DRY_RUN" == true ]] && return 0
    systemctl is-active --quiet nvidia-vgpu-mgr.service || die "NVIDIA vGPU manager is inactive. Check journalctl -u nvidia-vgpu-mgr."
    if ! out="$(nvidia-smi vgpu 2>&1)"; then
        die "nvidia-smi vgpu failed: $out. A reboot may be required. Run $0 --diagnose before retrying."
    fi
    if [[ "$out" == *"couldn't communicate with the NVIDIA driver"* ]]; then
        die "NVIDIA driver unavailable. Reboot and run $0 --diagnose."
    fi
    if [[ "$out" == *"No supported devices in vGPU mode"* ]]; then
        # Community support runs inside the services, outside the nvidia-smi process.
        if [[ "$VGPU_SUPPORT" != Yes ]] || ! nvidia-smi >/dev/null; then
            die "No supported device in vGPU mode."
        fi
    fi
    profiles="$(mdevctl types)" || die "Cannot query vGPU profiles with mdevctl types."
    count="$(grep -Ec '^[[:space:]]*nvidia-[0-9]+([[:space:]]|$)' <<<"$profiles")"
    (( count > 0 )) || die "No NVIDIA vGPU profiles available. Reboot and run $0 --diagnose."
    log_info "NVIDIA driver loaded ($count profiles)"
}

activate_and_verify_driver() {
    enable_services
    enable_sriov
    verify_installation
    report_sriov
}

print_guest_driver_info() {
    printf '\n'
    log_info "Install the matching guest driver inside each VM (the versions must belong to the same vGPU release $DRIVER_BRANCH):"
    [[ -n "$C_GUEST_LINUX" ]] && log_hint "Linux:   guest driver version $C_GUEST_LINUX (package file NVIDIA-Linux-x86_64-<version>-grid.run)"
    [[ -n "$C_GUEST_WIN" ]] && log_hint "Windows: guest driver version $C_GUEST_WIN (package file *_grid_win*_dch_64bit_international.exe)"
    log_hint "Release notes: https://docs.nvidia.com/vgpu/${DRIVER_BRANCH%%.*}.0/grid-vgpu-release-notes-generic-linux-kvm/index.html"
    log_hint "All guest drivers are in the same NVIDIA Licensing Portal package as the host driver."
}
