# shellcheck shell=bash
# GPU detection, database lookup, selection and PCI passthrough of the remaining GPUs.

GPU_DB_FILES=("$SCRIPT_DIR/data/gpu_info.local.psv" "$SCRIPT_DIR/data/gpu_info.psv")

GPU_ADDR=() GPU_DEVID=() GPU_DESC=() GPU_SUPPORT=() GPU_BRANCHES=() GPU_CHIP=()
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
    GPU_ADDR=() GPU_DEVID=() GPU_DESC=() GPU_SUPPORT=() GPU_BRANCHES=() GPU_CHIP=()
    # -D: full domain address, -nn: numeric ids; class 0300 = VGA, 0302 = 3D controller
    while read -r line; do
        [[ -z "$line" ]] && continue
        addr="${line%% *}"
        is_virtual_function "$addr" && continue   # SR-IOV VFs of an already listed GPU
        devid="$(grep -oE '\[10de:[0-9a-fA-F]{4}\]' <<<"$line" | head -n1 | cut -d: -f2 | tr -d ']')"
        [[ -n "$devid" ]] || continue
        GPU_ADDR+=("$addr")
        GPU_DEVID+=("${devid,,}")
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
    local first=true
    for i in "${SELECTED[@]}"; do
        if [[ "${GPU_SUPPORT[$i]}" == No || "${GPU_SUPPORT[$i]}" == Unknown ]]; then
            apply_force_support "$i"
        fi
        case "${GPU_SUPPORT[$i]}" in
            Yes) VGPU_SUPPORT=Yes ;;   # any unlock card means the unlock path is needed
            Native) [[ "$VGPU_SUPPORT" == Yes ]] || VGPU_SUPPORT=Native ;;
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

# Highest supported major branch of the selection, e.g. 16 for Pascal
max_supported_major() {
    tr ';' '\n' <<<"$SUPPORTED_BRANCHES" | grep -E '^[0-9]+$' | sort -n | tail -n1
}

iommu_group_of() {
    basename "$(readlink -f "/sys/bus/pci/devices/$1/iommu_group" 2>/dev/null)" 2>/dev/null
}

# Bind every non-selected GPU (and the rest of its IOMMU group) to vfio-pci (#30).
configure_passthrough() {
    local n="${#GPU_ADDR[@]}" i dev group selected_groups=() rules=() skipped=false
    (( n > 1 )) || return 0
    ((${#SELECTED[@]} < n)) || return 0
    ask_yn "Bind the other NVIDIA GPU(s) to vfio-pci for PCI passthrough?" y || {
        log_note "Leaving the other GPUs untouched."
        return 0
    }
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
        if [[ -n "$group" && -d "/sys/kernel/iommu_groups/$group/devices" ]]; then
            for dev in /sys/kernel/iommu_groups/"$group"/devices/*; do
                rules+=("$(basename "$dev")")
            done
        else
            rules+=("${GPU_ADDR[$i]}")
            # also the GPU's audio/USB functions
            for dev in /sys/bus/pci/devices/"${GPU_ADDR[$i]%.*}".*; do
                [[ -e "$dev" ]] && rules+=("$(basename "$dev")")
            done
        fi
    done
    ((${#rules[@]})) || return 0
    {
        echo "# Managed by proxmox-vgpu-installer - non-vGPU GPUs bound to vfio-pci"
        printf '%s\n' "${rules[@]}" | sort -u | while read -r dev; do
            printf 'ACTION=="add", SUBSYSTEM=="pci", KERNELS=="%s", DRIVERS=="*", ATTR{driver_override}="vfio-pci"\n' "$dev"
        done
    } | write_file /etc/udev/rules.d/90-vfio-pci.rules
    log_info "Passthrough configured for: $(printf '%s ' "${rules[@]}" | tr ' ' '\n' | sort -u | tr '\n' ' ')"
    [[ "$skipped" == true ]] && log_hint "Tip: move cards to other slots or enable ACS in the BIOS to split IOMMU groups."
    return 0
}
