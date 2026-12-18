# shellcheck shell=bash
# GPU detection, database lookup, selection and PCI passthrough of the remaining GPUs.

GPU_DB_FILES=("$SCRIPT_DIR/data/gpu_info.local.psv" "$SCRIPT_DIR/data/gpu_info.psv")

GPU_ADDR=() GPU_DEVID=() GPU_DESC=() GPU_SUPPORT=() GPU_BRANCHES=() GPU_CHIP=() GPU_CLASS=()
SELECTED=()            # indexes into GPU_* arrays
VGPU_SUPPORT=""        # Yes (vgpu_unlock) | Native | No
SUPPORTED_BRANCHES=""  # ;-separated major branches supported by every selected GPU
export SELECTED_ADDRS=""  # comma separated PCI addresses of the vGPU GPUs (used by other modules)

# gpu_lookup <deviceid> -> "vendor|device|description|vgpu|driver|chip" (first match wins)
gpu_lookup() {
    local id="${1,,}" f
    for f in "${GPU_DB_FILES[@]}"; do
        [[ -f "$f" ]] || continue
        awk -F'|' -v id="$id" '!/^#/ && tolower($2) == id { print; found=1; exit } END { exit !found }' "$f" && return 0
    done
    return 1
}

detect_gpus() {
    local line addr devid info
    GPU_ADDR=() GPU_DEVID=() GPU_DESC=() GPU_SUPPORT=() GPU_BRANCHES=() GPU_CHIP=() GPU_CLASS=()
    # -D: full domain address, -nn: numeric ids; class 0300 = VGA, 0302 = 3D controller
    while read -r line; do
        [[ -z "$line" ]] && continue
        addr="${line%% *}"
        is_virtual_function "$addr" && continue   # SR-IOV VFs of an already listed GPU
        devid="$(grep -oE '\[10de:[0-9a-fA-F]{4}\]' <<<"$line" | head -n1 | cut -d: -f2 | tr -d ']')"
        [[ -n "$devid" ]] || continue
        GPU_ADDR+=("$addr")
        GPU_DEVID+=("${devid,,}")
        if [[ "$line" == *"[0302]"* ]]; then GPU_CLASS+=(0302); else GPU_CLASS+=(0300); fi
        if info="$(gpu_lookup "$devid")"; then
            IFS='|' read -r _ _ desc vgpu driver chip <<<"$info"
            GPU_DESC+=("$desc"); GPU_SUPPORT+=("${vgpu:-No}"); GPU_BRANCHES+=("$driver"); GPU_CHIP+=("${chip:-Unknown}")
        else
            GPU_DESC+=("$(sed -E 's/^[^ ]+ [^:]+: NVIDIA Corporation //; s/ \[10de:.*//' <<<"$line")")
            GPU_SUPPORT+=("Unknown"); GPU_BRANCHES+=(""); GPU_CHIP+=("Unknown")
        fi
    done < <(lspci -Dnn | grep -E '\[03(00|02)\]:.*\[10de:')
    # Fallback for lspci builds without class codes in brackets
    if ((${#GPU_ADDR[@]} == 0)); then
        while read -r line; do
            [[ -z "$line" ]] && continue
            addr="${line%% *}"
            is_virtual_function "$addr" && continue
            devid="$(grep -oE '\[10de:[0-9a-fA-F]{4}\]' <<<"$line" | head -n1 | cut -d: -f2 | tr -d ']')"
            [[ -n "$devid" ]] || continue
            GPU_ADDR+=("$addr"); GPU_DEVID+=("${devid,,}")
            if [[ "$line" == *"3D controller"* ]]; then GPU_CLASS+=(0302); else GPU_CLASS+=(0300); fi
            if info="$(gpu_lookup "$devid")"; then
                IFS='|' read -r _ _ desc vgpu driver chip <<<"$info"
                GPU_DESC+=("$desc"); GPU_SUPPORT+=("${vgpu:-No}"); GPU_BRANCHES+=("$driver"); GPU_CHIP+=("${chip:-Unknown}")
            else
                GPU_DESC+=("NVIDIA device $devid"); GPU_SUPPORT+=("Unknown"); GPU_BRANCHES+=(""); GPU_CHIP+=("Unknown")
            fi
        done < <(lspci -Dnn | grep -Ei '(VGA compatible controller|3D controller).*NVIDIA')
    fi
}

describe_support() {
    local i="$1"
    case "${GPU_SUPPORT[$i]}" in
        Yes)    echo "vGPU via vgpu_unlock (driver branches: ${GPU_BRANCHES[$i]//;/, })" ;;
        Native) echo "native vGPU (driver branches: ${GPU_BRANCHES[$i]//;/, })" ;;
        No)     echo "not vGPU capable" ;;
        *)      echo "unknown vGPU capability (not in database)" ;;
    esac
}

# Applies --force-support (#12, #23, #26): treat unknown/unsupported cards as capable.
apply_force_support() {
    local i="$1"
    [[ -n "${FORCE_SUPPORT:-}" ]] || return 0
    log_warn "Forcing '${GPU_DESC[$i]}' to vGPU support '$FORCE_SUPPORT' (--force-support)."
    GPU_SUPPORT[i]="$FORCE_SUPPORT"
    if [[ -z "${GPU_BRANCHES[$i]}" ]]; then
        GPU_BRANCHES[i]="$(catalog_major_branches)"
    fi
}

# Interactive alternative to --force-support for a card that is marked No or is unknown.
# Never forces by itself and never changes --yes/automation behaviour.
prompt_gpu_override() {
    local i="$1" choice
    [[ -z "${FORCE_SUPPORT:-}" ]] || return 0
    [[ "$ASSUME_YES" != true ]] || return 1
    printf '\n'
    log_warn "${GPU_DESC[$i]} [10de:${GPU_DEVID[$i]}] is $(describe_support "$i")."
    log_note "Forcing support is experimental: vgpu_unlock can only help cards in a supported chip family;"
    log_note "for example Ampere consumer/workstation cards still have no vGPU support."
    choice="$(ask "Force this card? type 'u' for vgpu_unlock, 'n' for Native, or Enter to abort" "")"
    case "${choice,,}" in
        u|unlock|y|yes)
            GPU_SUPPORT[i]=Yes
            [[ -n "${GPU_BRANCHES[$i]}" ]] || GPU_BRANCHES[i]="$(catalog_major_branches)"
            log_warn "Forcing '${GPU_DESC[$i]}' to vGPU support 'Yes' (interactive override)."
            ;;
        n|native)
            GPU_SUPPORT[i]=Native
            [[ -n "${GPU_BRANCHES[$i]}" ]] || GPU_BRANCHES[i]="$(catalog_major_branches)"
            log_warn "Forcing '${GPU_DESC[$i]}' to vGPU support 'Native' (interactive override)."
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# Intersection of ;-separated lists
intersect_branches() {
    local a="$1" b="$2" x out=()
    [[ -z "$a" ]] && { echo "$b"; return; }
    for x in ${a//;/ }; do
        [[ ";$b;" == *";$x;"* ]] && out+=("$x")
    done
    local IFS=';'; echo "${out[*]}"
}

# select_gpus - interactive (or --gpu) selection; fills SELECTED, VGPU_SUPPORT, SUPPORTED_BRANCHES (#15)
select_gpus() {
    local i n="${#GPU_ADDR[@]}" answer idx
    if (( n == 0 )); then
        log_warn "No NVIDIA GPU detected."
        ask_yn "Continue anyway?" n || exit 0
        VGPU_SUPPORT="${FORCE_SUPPORT:-Unknown}"
        SUPPORTED_BRANCHES="$(catalog_major_branches)"
        return 0
    fi

    printf '\n'
    log_info "Found $n NVIDIA GPU(s):"
    for ((i = 0; i < n; i++)); do
        printf '    %d) %s  %s [10de:%s]\n       %s\n' "$((i + 1))" "${GPU_ADDR[$i]}" "${GPU_DESC[$i]}" "${GPU_DEVID[$i]}" "$(describe_support "$i")"
    done
    printf '\n'

    if (( n == 1 )); then
        SELECTED=(0)
    else
        local default=""
        for ((i = 0; i < n; i++)); do
            [[ "${GPU_SUPPORT[$i]}" == Yes || "${GPU_SUPPORT[$i]}" == Native ]] && { default="$((i + 1))"; break; }
        done
        log_note "Select the GPU(s) to use for vGPU, comma separated (e.g. 1,3). Use the same model/generation."
        log_note "Unselected GPUs can be bound to vfio-pci for regular PCI passthrough."
        answer="${GPU_SELECTION:-$(ask "GPU number(s)" "${default:-1}")}"
        SELECTED=()
        for idx in ${answer//,/ }; do
            if ! [[ "$idx" =~ ^[0-9]+$ ]] || (( idx < 1 || idx > n )); then
                die "Invalid GPU number '$idx' (valid: 1-$n)."
            fi
            [[ " ${SELECTED[*]} " == *" $((idx - 1)) "* ]] || SELECTED+=("$((idx - 1))")
        done
        ((${#SELECTED[@]})) || die "No GPU selected."
    fi

    VGPU_SUPPORT="" SUPPORTED_BRANCHES=""
    local first=true has_unlock=false has_native=false
    for i in "${SELECTED[@]}"; do
        if [[ "${GPU_SUPPORT[$i]}" == No || "${GPU_SUPPORT[$i]}" == Unknown ]]; then
            prompt_gpu_override "$i" || true
            apply_force_support "$i"
        fi
        case "${GPU_SUPPORT[$i]}" in
            Yes) VGPU_SUPPORT=Yes; has_unlock=true ;;   # any unlock card means the unlock path is needed
            Native) [[ "$VGPU_SUPPORT" == Yes ]] || VGPU_SUPPORT=Native; has_native=true ;;
            *)
                log_error "${GPU_DESC[$i]} is $(describe_support "$i")."
                log_hint "If you know it works, re-run with --force-support Yes (vgpu_unlock) or --force-support Native."
                log_hint "Please also report it so data/gpu_info.psv can be updated."
                exit 1
                ;;
        esac
        if [[ "$first" == true ]]; then
            SUPPORTED_BRANCHES="${GPU_BRANCHES[$i]}"; first=false
        else
            SUPPORTED_BRANCHES="$(intersect_branches "$SUPPORTED_BRANCHES" "${GPU_BRANCHES[$i]}")"
        fi
    done
    [[ -n "$SUPPORTED_BRANCHES" ]] || die "The selected GPUs do not share a common vGPU driver branch. Select GPUs of the same generation."

    if [[ "$has_unlock" == true && "$has_native" == true ]]; then
        log_warn "You selected a natively supported card together with a consumer card that needs vgpu_unlock."
        log_hint "vgpu_unlock is loaded for every GPU, so the native card can be presented as another model"
        log_hint "(for example a Tesla P4 offering P40 profiles). Use the native card(s) for vGPU and pass the"
        log_hint "consumer card through, or use only consumer cards."
        ask_yn "Continue with this mix anyway?" n || die "Select either native or vgpu_unlock GPUs."
    fi
    check_display_mode

    for i in "${SELECTED[@]}"; do
        log_info "Selected for vGPU: ${GPU_ADDR[$i]} ${GPU_DESC[$i]}"
    done
    if [[ "$VGPU_SUPPORT" == Yes ]]; then
        log_note "Mode: vgpu_unlock (consumer/unsupported GPU), branches ${SUPPORTED_BRANCHES//;/, }"
    else
        log_note "Mode: native vGPU, branches ${SUPPORTED_BRANCHES//;/, }"
    fi

    local addrs=()
    for i in "${SELECTED[@]}"; do addrs+=("${GPU_ADDR[$i]}"); done
    SELECTED_ADDRS="$(IFS=,; echo "${addrs[*]}")"
    determine_sriov
}

# Workstation cards with display outputs (RTX A5000/A6000, A40, L40/L40S, RTX Ada and Blackwell
# workstation cards) ship in display mode, where they show up as a VGA controller [0300] and vGPU does
# not work. NVIDIA's displaymodeselector switches them to a mode without displays, after which they
# appear as a 3D controller [0302]. SR-IOV-capable chips are the ones this applies to.
check_display_mode() {
    local i
    for i in "${SELECTED[@]}"; do
        [[ "${GPU_SUPPORT[$i]}" == Native && "${GPU_CLASS[$i]:-}" == 0300 ]] || continue
        chip_needs_sriov "${GPU_CHIP[$i]}" || continue
        log_warn "${GPU_DESC[$i]} (${GPU_ADDR[$i]}) is in display mode (VGA controller)."
        log_hint "vGPU needs the display outputs disabled. Run NVIDIA's displaymodeselector tool"
        log_hint "(from the NVIDIA Licensing Portal, 'Display Mode Selector') with --gpumode physical_display_disabled,"
        log_hint "reboot, and check that lspci lists the card as '3D controller'. See docs/TROUBLESHOOTING.md."
    done
    return 0
}

# Highest supported major branch of the selection, e.g. 16 for Pascal
max_supported_major() {
    tr ';' '\n' <<<"$SUPPORTED_BRANCHES" | grep -E '^[0-9]+$' | sort -n | tail -n1
}

IOMMU_GROUPS_DIR="${IOMMU_GROUPS_DIR:-/sys/kernel/iommu_groups}"
VFIO_RULES=/etc/udev/rules.d/90-vfio-pci.rules
VFIO_HEADER='# Managed by proxmox-vgpu-installer - non-vGPU GPUs bound to vfio-pci'
VFIO_CHANGED=false

iommu_group_of() {
    local link
    link="$(readlink -f "${PCI_SYSFS:-/sys/bus/pci/devices}/$1/iommu_group" 2>/dev/null)" || return 0
    [[ -n "$link" ]] && basename "$link"
}

# passthrough_rule <pci address>: udev rule that binds exactly this device to vfio-pci.
# It matches vendor and device id as well as the address, so a different card (or a NIC)
# that later appears at the same address is left alone. Bridges are never bound.
passthrough_rule() {
    local dev="$1" sys="${PCI_SYSFS:-/sys/bus/pci/devices}/$1" vendor device class
    vendor="$(cat "$sys/vendor" 2>/dev/null)"; device="$(cat "$sys/device" 2>/dev/null)"
    class="$(cat "$sys/class" 2>/dev/null)"
    if [[ "$class" == 0x0604* ]]; then
        log_note "Not binding PCI bridge $dev to vfio-pci (it stays with the host)." >&2
        return 0
    fi
    if [[ -z "$vendor" || -z "$device" ]]; then
        log_warn "Cannot read the ids of $dev; skipping it. Bind it by hand if you need passthrough."
        return 0
    fi
    printf 'ACTION=="add", SUBSYSTEM=="pci", KERNELS=="%s", ATTR{vendor}=="%s", ATTR{device}=="%s", ATTR{driver_override}="vfio-pci"\n' \
        "$dev" "$vendor" "$device"
}

# Replace only the installer block. Older versions wrote no end marker.
sync_passthrough_rules() {
    local body="$1" old="" manual="" updated="" end='# End proxmox-vgpu-installer'
    if [[ -f "$VFIO_RULES" ]]; then
        old="$(cat "$VFIO_RULES")" || die "Cannot read $VFIO_RULES"
        if [[ "${old%%$'\n'*}" != "$VFIO_HEADER" ]]; then
            [[ -z "$body" ]] || die "Refusing to overwrite unmanaged $VFIO_RULES"
            return 0
        fi
        manual="$(awk -v end="$end" '
            NR == 1 { managed=1; next }
            managed && $0 == end { managed=0; next }
            managed && /^ACTION=="add", SUBSYSTEM=="pci", KERNELS=="[^"]+", DRIVERS=="\*", ATTR\{driver_override\}="vfio-pci"$/ { next }
            managed && /^ACTION=="add", SUBSYSTEM=="pci", KERNELS=="[^"]+", ATTR\{vendor\}=="[^"]+", ATTR\{device\}=="[^"]+", ATTR\{driver_override\}="vfio-pci"$/ { next }
            { managed=0; print }
        ' "$VFIO_RULES")" || die "Cannot parse $VFIO_RULES"
    fi
    if [[ -n "$body" ]]; then
        updated="$VFIO_HEADER"$'\n'"$body"$'\n'"$end"
    fi
    [[ -z "$manual" ]] || updated="${updated:+$updated$'\n'}$manual"
    [[ "$old" != "$updated" ]] || return 0
    if [[ -n "$updated" ]]; then
        write_file "$VFIO_RULES" <<<"$updated" || die "Cannot update $VFIO_RULES"
    else
        run_or_die "Removing obsolete passthrough rules" rm -f "$VFIO_RULES"
    fi
    # shellcheck disable=SC2034  # step1 requires a reboot after binding changes
    VFIO_CHANGED=true
    run "Reloading udev rules" udevadm control --reload-rules || log_warn "Reloading udev rules failed."
}

# Bind every non-selected GPU (and the rest of its IOMMU group) to vfio-pci (#30).
configure_passthrough() {
    local n="${#GPU_ADDR[@]}" i dev group selected_groups=() rules=() skipped=false
    (( n > 0 )) || return 0
    if ((${#SELECTED[@]} == n)) || ! ask_yn "Bind the other NVIDIA GPU(s) to vfio-pci for PCI passthrough?" y; then
        sync_passthrough_rules ""
        return 0
    fi
    if ! iommu_active; then
        log_warn "IOMMU is not active yet; passthrough rules will be written but cannot be validated until after reboot."
    fi
    for i in "${SELECTED[@]}"; do
        group="$(iommu_group_of "${GPU_ADDR[$i]}")"
        [[ -n "$group" ]] && selected_groups+=("$group")
    done
    for ((i = 0; i < n; i++)); do
        [[ " ${SELECTED[*]} " == *" $i "* ]] && continue
        group="$(iommu_group_of "${GPU_ADDR[$i]}")"
        if [[ -n "$group" && " ${selected_groups[*]} " == *" $group "* ]]; then
            log_warn "${GPU_ADDR[$i]} shares IOMMU group $group with a vGPU card; skipping it (it cannot be passed through separately)."
            skipped=true
            continue
        fi
        if [[ -n "$group" && -d "$IOMMU_GROUPS_DIR/$group/devices" ]]; then
            for dev in "$IOMMU_GROUPS_DIR/$group"/devices/*; do
                [[ -e "$dev" ]] && rules+=("$(basename "$dev")")
            done
        else
            rules+=("${GPU_ADDR[$i]}")
            # also the GPU's audio/USB functions
            for dev in "${PCI_SYSFS:-/sys/bus/pci/devices}/${GPU_ADDR[$i]%.*}".*; do
                [[ -e "$dev" ]] && rules+=("$(basename "$dev")")
            done
        fi
    done
    ((${#rules[@]})) || { sync_passthrough_rules ""; return 0; }
    local body
    body="$(printf '%s\n' "${rules[@]}" | sort -u | while read -r dev; do passthrough_rule "$dev"; done)"
    sync_passthrough_rules "$body"
    if [[ -z "$body" ]]; then
        log_warn "No device could be bound to vfio-pci."
        return 0
    fi
    log_info "Passthrough configured for: $(grep -oE 'KERNELS=="[^"]+"' <<<"$body" | cut -d'"' -f2 | tr '\n' ' ')"
    [[ "$skipped" == true ]] && log_hint "Tip: move cards to other slots or enable ACS in the BIOS to split IOMMU groups."
    return 0
}
