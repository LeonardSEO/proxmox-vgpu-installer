# shellcheck shell=bash
# Experimental merged-driver builder using the third-party vGPU-Unlock-Patcher. This path is
# opt-in and never replaces the normal vgpu-proxmox + vgpu_unlock-rs flow by default.

MERGED_CATALOG="${MERGED_CATALOG:-$SCRIPT_DIR/data/merged.tsv}"
MERGED_LOCAL_CATALOG="${MERGED_LOCAL_CATALOG:-$SCRIPT_DIR/data/merged.local.tsv}"
MERGED_DIR="${MERGED_DIR:-$WORK_DIR/merged}"
MERGED_RELEASE=""
MERGED_MODE="vgpu-kvm"
MERGED_INSTALL=false
M_RELEASE="" M_REPO="" M_BRANCH="" M_COMMIT="" M_VGPU="" M_VGPU_SHA256="" M_GNRL="" M_GNRL_SHA256="" M_GRID="" M_GRID_SHA256="" M_MODES="" M_LABEL=""

merged_lines() {
    local f
    for f in "$MERGED_LOCAL_CATALOG" "$MERGED_CATALOG"; do
        [[ -f "$f" ]] && grep -vE '^[[:space:]]*(#|$)' "$f"
    done | awk -F'|' '!seen[$1]++'
}

merged_list() {
    printf '%-7s %-16s %-10s %s\n' RELEASE PATCHER_BRANCH MODES LABEL
    merged_lines | while IFS='|' read -r r _ b _ _ _ _ _ _ _ modes label; do
        printf '%-7s %-16s %-10s %s\n' "$r" "$b" "$modes" "$label"
    done
}

# merged_lookup <vgpu-release> - fills M_* ; returns 1 when unknown
merged_lookup() {
    local line
    line="$(merged_lines | awk -F'|' -v r="$1" '$1 == r { print; exit }')"
    [[ -n "$line" ]] || return 1
    IFS='|' read -r M_RELEASE M_REPO M_BRANCH M_COMMIT M_VGPU M_VGPU_SHA256 M_GNRL M_GNRL_SHA256 M_GRID M_GRID_SHA256 M_MODES M_LABEL <<<"$line"
}

# _merged_verify_input <label> <file> <expected-sha256>
_merged_verify_input() {
    local label="$1" file="$2" expected="${3:-}"
    if [[ ! "${expected,,}" =~ ^[0-9a-f]{64}$ ]]; then
        log_error "Missing or invalid SHA256 for $label input $(basename "$file") in $MERGED_CATALOG."
        log_hint "Add the file's 64-hex SHA256 in the matching column of data/merged.tsv, or override the release in data/merged.local.tsv."
        return 1
    fi
    if ! verify_sha256_file "$file" "$expected"; then
        log_error "Refusing unverified $label input $(basename "$file")."
        return 1
    fi
    log_info "SHA256 verified for $(basename "$file") ($label input)"
    return 0
}

_merged_stage_local() {
    local filename="$1" dest="$2" candidate
    [[ -f "$dest/$filename" ]] && return 0
    candidate="$(find "$WORK_DIR" "$SCRIPT_DIR" "$PWD" -maxdepth 2 -type f -name "$filename" -print -quit 2>/dev/null || true)"
    [[ -n "$candidate" ]] || return 1
    trusted_file "$candidate" || { log_warn "Ignoring $candidate: it must be owned by root and not group/world writable."; return 1; }
    log_info "Staging $filename from $candidate"
    cp -f "$candidate" "$dest/$filename"
}

_merged_stage_inputs() {
    local dest="$1"
    # --file can provide the vGPU host driver or one of the extra NVIDIA .run files.
    if [[ -n "${DRIVER_PATH:-}" && -f "${DRIVER_PATH:-}" ]]; then
        local pbase; pbase="$(basename "$DRIVER_PATH")"
        if [[ "$pbase" == "$M_VGPU" || "$pbase" == "$M_GNRL" || "$pbase" == "$M_GRID" ]]; then
            log_info "Staging $pbase from --file"
            cp -f "$DRIVER_PATH" "$dest/$pbase"
        fi
    fi
    if [[ -n "${DRIVER_URL:-}" ]]; then
        local ubase; ubase="$(filename_from_url "$DRIVER_URL" 2>/dev/null || true)"
        if [[ "$ubase" == "$M_VGPU" || "$ubase" == "$M_GNRL" || "$ubase" == "$M_GRID" ]]; then
            if [[ -f "$dest/$ubase" ]]; then
                log_note "Using already downloaded $dest/$ubase"
            else
                download_url "$DRIVER_URL" "$dest/$ubase"
            fi
        else
            log_warn "Ignoring --url: filename '$ubase' is not one of $M_VGPU, $M_GNRL or $M_GRID."
        fi
    fi
    _merged_stage_local "$M_VGPU" "$dest" || {
        if [[ "${MIRROR_MODE:-false}" == true ]]; then
            local expected_host spec url kind name
            expected_host="$(sed -n 's/^NVIDIA-Linux-x86_64-\([0-9.]*\)-vgpu-kvm\.run$/\1/p' <<<"$M_VGPU")"
            spec="$(mirror_resolve_host "$M_RELEASE" "$expected_host" || true)"
            IFS='|' read -r url kind name <<<"$spec"
            if [[ -n "$url" && "$kind" == run ]]; then
                mirror_download_asset "$url" "$dest/$M_VGPU" run "$M_VGPU_SHA256" || return 1
            elif [[ -n "$url" && "$kind" == zip ]]; then
                local tmpzip="$dest/${name:-merged-input.zip}"
                mirror_download_asset "$url" "$tmpzip" zip || return 1
                rm -rf "$dest/extract-input"; mkdir -p "$dest/extract-input"
                unzip -q -o "$tmpzip" -d "$dest/extract-input" || return 1
                local found; found="$(find "$dest/extract-input" -type f -name "$M_VGPU" -print -quit)"
                [[ -n "$found" ]] && cp -f "$found" "$dest/$M_VGPU"
            fi
        fi
    }
    [[ -f "$dest/$M_VGPU" ]] || { log_error "Missing VGPU input: $M_VGPU"; log_hint "Pass it with --file, place it in $WORK_DIR or use --mirror."; return 1; }
    _merged_verify_input VGPU "$dest/$M_VGPU" "$M_VGPU_SHA256" || return 1
    if [[ "$MERGED_MODE" == general-merge ]]; then
        _merged_stage_local "$M_GNRL" "$dest" || {
            log_error "Missing GNRL input: $M_GNRL for general-merge."
            log_hint "Download the matching NVIDIA .run file and pass --file /path/to/$M_GNRL (and/or $M_GRID)."
            return 1
        }
        _merged_verify_input GNRL "$dest/$M_GNRL" "$M_GNRL_SHA256" || return 1
    fi
    if [[ -f "$dest/$M_GRID" ]]; then
        _merged_verify_input GRID "$dest/$M_GRID" "$M_GRID_SHA256" || return 1
    fi
    return 0
}

run_merged_driver() {
    local release="${MERGED_RELEASE:-}" mode="${MERGED_MODE:-vgpu-kvm}" dest produced="" target_dir sb_args=() args=(--dkms -m=kernel -s)
    if [[ -z "$release" ]]; then
        merged_list
        release="$(ask "Merged-driver vGPU release (e.g. 19.5)" "")"
    fi
    if ! merged_lookup "$release"; then
        die "Unknown merged-driver release '$release'. Run --list-merged-drivers for supported combinations."
    fi
    if [[ " $M_MODES " != *" $mode "* ]]; then
        die "Mode '$mode' is not supported for $M_RELEASE (allowed: $M_MODES)."
    fi
    if [[ "$(state_get STEP)" != "2" && "$(state_get STEP)" != "done" ]]; then
        die "Finish step 1 and reboot before using the experimental merged-driver builder."
    fi
    load_selection_state
    log_info "Experimental merged-driver target: $M_LABEL (patcher $M_BRANCH, mode $mode)"
    dest="$MERGED_DIR/$M_BRANCH"
    if [[ "${DRY_RUN:-false}" == true ]]; then
        log_note "[dry-run] experimental merged driver: $M_RELEASE (patcher $M_BRANCH @ $M_COMMIT), mode $mode"
        log_note "[dry-run] would checkout $M_REPO, stage $M_VGPU + $M_GNRL (if general-merge), run patch.sh --repack $mode and optionally install"
        return 0
    fi
    ensure_packages git build-essential patch patchelf unzip
    if [[ -d "$dest/.git" ]]; then
        run "Fetching pinned patcher commit $M_BRANCH" git -C "$dest" fetch --depth 1 origin "$M_COMMIT" || die "Could not fetch pinned patcher commit."
    else
        mkdir -p "$MERGED_DIR"
        run "Cloning experimental patcher $M_BRANCH" git clone --no-checkout "$M_REPO" "$dest" || die "Could not clone patcher repository."
        run "Fetching pinned patcher commit $M_BRANCH" git -C "$dest" fetch --depth 1 origin "$M_COMMIT" || die "Could not fetch pinned patcher commit $M_COMMIT."
    fi
    run_or_die "Checking out pinned patcher commit" git -C "$dest" checkout --detach "$M_COMMIT"
    [[ "$(git -C "$dest" rev-parse HEAD)" == "$M_COMMIT" ]] || die "Patcher checkout is not the pinned commit $M_COMMIT."
    [[ -f "$dest/patch.sh" ]] || die "Patcher checkout has no patch.sh."
    _merged_stage_inputs "$dest" || return 1
    log_warn "Running third-party patch.sh --repack $mode as root (experimental, can take several minutes)."
    ( cd "$dest" && run_or_die "Patching merged driver ($M_BRANCH $mode)" bash ./patch.sh --repack "$mode" ) || die "Merged-driver patching failed. See $LOG_FILE."
    produced="$(find "$dest" -maxdepth 1 -type f -name '*-patched.run' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n1 | cut -d' ' -f2- || true)"
    if [[ -z "$produced" ]]; then
        if [[ "$mode" == general-merge ]]; then
            target_dir="$dest/${M_GNRL%.run}-merged-vgpu-kvm-patched"
        else
            target_dir="$dest/${M_VGPU%.run}-patched"
        fi
        if [[ -x "$target_dir/nvidia-installer" ]]; then
            produced="DIR:$target_dir"
        fi
    fi
    [[ -n "$produced" ]] || die "Merged build produced no *-patched.run or patched installer directory."
    log_info "Merged output ready: $produced"
    if [[ "${MERGED_INSTALL:-false}" != true ]]; then
        ask_yn "Install the experimental merged driver now (replaces the installed NVIDIA driver)?" n || {
            log_note "Merged build kept at $produced. Re-run with --merged-install to install."
            return 0
        }
    fi
    if have nvidia-uninstall; then
        run "Removing previously installed NVIDIA driver" nvidia-uninstall -s || true
    fi
    mapfile -t sb_args < <(secure_boot_installer_args)
    args+=("${sb_args[@]}")
    if [[ "$produced" == DIR:* ]]; then
        target_dir="${produced#DIR:}"
        ( cd "$target_dir" && run_or_die "Installing deprecated merged driver directory" ./nvidia-installer "${args[@]}" ) || die "Merged driver directory installation failed."
    else
        chmod +x "$produced"
        run_or_die "Installing experimental merged driver" "$produced" "${args[@]}"
    fi
    # shellcheck disable=SC2034  # read by print_guest_driver_info in lib/driver.sh
    DRIVER_BRANCH="$M_RELEASE"
    state_set MERGED_BRANCH "$M_BRANCH"
    state_set MERGED_MODE "$mode"
    state_set MERGED_OUTPUT "$produced"
    state_set DRIVER_BRANCH "$M_RELEASE"
    state_set STEP "done"
    enable_services || true
    verify_installation
    catalog_get "$M_RELEASE" || true
    print_guest_driver_info
    log_info "Experimental merged driver installed. Reboot is recommended."
}
