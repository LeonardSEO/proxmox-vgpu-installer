#!/usr/bin/env bash
# NVIDIA vGPU installer for Proxmox VE 7, 8 and 9.
# Originally by wvthoog.nl - https://github.com/wvthoog/proxmox-vgpu-installer
# shellcheck disable=SC2034

set -o pipefail
set -u

SCRIPT_VERSION="2.2.0"

if [[ -z "${BASH_VERSINFO:-}" ]] || (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "This script needs bash 4.4 or newer." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

if [[ ! -f "$SCRIPT_DIR/lib/common.sh" || ! -f "$SCRIPT_DIR/data/drivers.tsv" ]]; then
    cat >&2 <<'EOF'
Since version 2.0 the installer consists of several files (lib/ and data/).
Download the complete repository instead of only proxmox-installer.sh, for example:

    apt install -y git
    git clone https://github.com/LeonardSEO/proxmox-vgpu-installer.git
    cd proxmox-vgpu-installer && ./proxmox-installer.sh

(or download and unpack the repository zip / tarball)
EOF
    exit 1
fi

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/system.sh
source "$SCRIPT_DIR/lib/system.sh"
# shellcheck source=lib/gpu.sh
source "$SCRIPT_DIR/lib/gpu.sh"
# shellcheck source=lib/sriov.sh
source "$SCRIPT_DIR/lib/sriov.sh"
# shellcheck source=lib/driver.sh
source "$SCRIPT_DIR/lib/driver.sh"
# shellcheck source=lib/unlock.sh
source "$SCRIPT_DIR/lib/unlock.sh"
# shellcheck source=lib/licensing.sh
source "$SCRIPT_DIR/lib/licensing.sh"
# shellcheck source=lib/extras.sh
source "$SCRIPT_DIR/lib/extras.sh"
# shellcheck source=lib/mirror.sh
source "$SCRIPT_DIR/lib/mirror.sh"
# shellcheck source=lib/lxc-browser.sh
source "$SCRIPT_DIR/lib/lxc-browser.sh"
# shellcheck source=lib/merged.sh
source "$SCRIPT_DIR/lib/merged.sh"

STEP="" ACTION="" DRIVER_PATH="" DRIVER_URL="" DRIVER_SHA256="" DRIVER_BRANCH=""
GPU_SELECTION="" FORCE_SUPPORT="" SKIP_KERNEL_CHECK=false LOOKUP_ID="" NATIVE_OVERRIDES=false

usage() {
    cat <<EOF
NVIDIA vGPU installer for Proxmox VE $SCRIPT_VERSION

Usage: $0 [options]

Without options an interactive menu is shown. After the first reboot the
installer continues with step 2 automatically.

Options:
  --step <1|2>            Force an installation step
  --file <path>           Use a local host driver (.run or NVIDIA .zip)
  --url <url>             Download the host driver from this URL (.run or .zip)
  --sha256 <hash>         Verify the driver file against this SHA256
  --driver <release>      Driver release from data/drivers.tsv, e.g. 19.4 or 16.14
  --gpu <n[,n]>           GPU number(s) to use for vGPU (see the detection list)
  --force-support <Yes|Native>
                          Treat GPUs that are unknown/unsupported in the database as
                          vgpu_unlock (Yes) or natively supported (Native)
  --native-overrides      Native GPUs: also install vgpu_unlock-rs with unlocking off, only to
                          use profile overrides (frame rate limiter, resolution). Experimental
  --mirror                Host driver: download from the unofficial Alist community mirror when
                          no local file or --url is given (NVIDIA portal stays the default)
  --guest-drivers <linux|windows|both>
                          Also download matching guest drivers from that mirror (requires --mirror)
  --lxc-fallback          On a mirror HTML challenge, use the experimental isolated browser LXC
  --merged-driver <release>
                          Experimental: build a merged driver with vGPU-Unlock-Patcher
  --merged-mode <vgpu-kvm|general-merge>  Patcher target mode (default vgpu-kvm)
  --merged-install        Install a successful merged build without asking
  --list-merged-drivers   Show merged-driver release combinations and exit
  --backup-mok            Back up the Secure Boot signing key/certificate and exit
  --cleanup-kernels       Show/remove old unused Proxmox kernel packages and exit
  --skip-kernel-check     Do not pin an older kernel, even if the driver may not build
  --yes                   Answer every question with its default (non-interactive)
  --dry-run               Show what would be done without changing anything
  --debug                 Show command output instead of only logging it
  --diagnose              Write a diagnostics report for bug reports and exit
  --list-drivers          Show the driver catalog and exit
  --lookup-gpu <id>       Look up a PCI device id (e.g. 1eb8) in the GPU database and exit
  --licensing             Open the licensing server menu
  --uninstall             Remove the vGPU installation
  --version               Print version and exit
  -h, --help              Show this help

Log file: $LOG_FILE
State:    $STATE_FILE
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            --step)              STEP="${2:?--step needs a value}"; shift 2 ;;
            --file)              DRIVER_PATH="${2:?--file needs a path}"; shift 2 ;;
            --url)               DRIVER_URL="${2:?--url needs a value}"; shift 2 ;;
            --sha256)            DRIVER_SHA256="${2:?--sha256 needs a value}"; shift 2 ;;
            --driver)            DRIVER_BRANCH="${2:?--driver needs a value}"; shift 2 ;;
            --gpu)               GPU_SELECTION="${2:?--gpu needs a value}"; shift 2 ;;
            --force-support)     FORCE_SUPPORT="${2:?--force-support needs Yes or Native}"; shift 2
                                 [[ "$FORCE_SUPPORT" == Yes || "$FORCE_SUPPORT" == Native ]] || die "--force-support must be Yes or Native" ;;
            --skip-kernel-check) SKIP_KERNEL_CHECK=true; shift ;;
            --native-overrides)  NATIVE_OVERRIDES=true; shift ;;
            --mirror)            MIRROR_MODE=true; shift ;;
            --guest-drivers)     GUEST_DRIVERS_MODE="${2:?--guest-drivers needs linux, windows or both}"; shift 2 ;;
            --lxc-fallback)      LXC_FALLBACK_MODE=true; shift ;;
            --merged-driver)     ACTION=merged-driver; MERGED_RELEASE="${2:?--merged-driver needs a release}"; shift 2 ;;
            --merged-mode)       MERGED_MODE="${2:?--merged-mode needs vgpu-kvm or general-merge}"; shift 2 ;;
            --merged-install)    MERGED_INSTALL=true; shift ;;
            --list-merged-drivers) ACTION=list-merged-drivers; shift ;;
            --backup-mok)        ACTION=backup-mok; shift ;;
            --cleanup-kernels)   ACTION=cleanup-kernels; shift ;;
            --yes|-y|--non-interactive) ASSUME_YES=true; shift ;;
            --dry-run)           DRY_RUN=true; shift ;;
            --debug)             DEBUG=true; shift ;;
            --diagnose)          ACTION=diagnose; shift ;;
            --list-drivers)      ACTION=list-drivers; shift ;;
            --lookup-gpu)        ACTION=lookup-gpu; LOOKUP_ID="${2:?--lookup-gpu needs an id}"; shift 2 ;;
            --licensing)         ACTION=licensing; shift ;;
            --uninstall)         ACTION=uninstall; shift ;;
            --version)           echo "$SCRIPT_VERSION"; exit 0 ;;
            -h|--help)           usage; exit 0 ;;
            *) log_error "Unknown option: $1"; usage; exit 1 ;;
        esac
    done
    [[ -z "$DRIVER_PATH" || -z "$DRIVER_URL" ]] || die "Use either --file or --url, not both."
    [[ -z "$STEP" || "$STEP" == 1 || "$STEP" == 2 ]] || die "--step must be 1 or 2"
    if [[ -n "$GUEST_DRIVERS_MODE" ]]; then
        [[ "$GUEST_DRIVERS_MODE" == linux || "$GUEST_DRIVERS_MODE" == windows || "$GUEST_DRIVERS_MODE" == both ]] \
            || die "--guest-drivers must be linux, windows or both"
        [[ "$MIRROR_MODE" == true ]] || die "--guest-drivers requires --mirror"
    fi
    [[ "$MERGED_MODE" == vgpu-kvm || "$MERGED_MODE" == general-merge ]] \
        || die "--merged-mode must be vgpu-kvm or general-merge"
}

banner() {
    cat <<EOF

${GREEN}        __________  __  __   ____           __        ____
${YELLOW} _   __${GREEN}/ ____/ __ \\/ / / /  /  _/___  _____/ /_____ _/ / /__  _____
${YELLOW}| | / /${GREEN} / __/ /_/ / / / /   / // __ \\/ ___/ __/ __ \`/ / / _ \\/ ___/
${YELLOW}| |/ /${GREEN} /_/ / ____/ /_/ /  _/ // / / (__  ) /_/ /_/ / / /  __/ /
${YELLOW}|___/${GREEN}\\____/_/    \\____/  /___/_/ /_/____/\\__/\\__,_/_/_/\\___/_/      ${NC}
${BLUE}originally by wvthoog.nl${NC}

NVIDIA vGPU installer $SCRIPT_VERSION for Proxmox VE
Proxmox VE $PVE_VERSION ($DEBIAN_CODENAME), kernel $RUNNING_KERNEL, bootloader $(detect_bootloader)$(secure_boot_enabled && printf ', Secure Boot on')

EOF
}

list_drivers() {
    printf '%-7s %-12s %-9s %-10s %s\n' RELEASE HOST MAXKERNEL DOWNLOAD NOTES
    catalog_lines | while IFS='|' read -r b h k m u gl gw n s; do
        printf '%-7s %-12s %-9s %-10s %s\n' "$b" "$h" "${k:-?}" "$([[ -n $u ]] && echo yes || echo portal)" "$n"
    done
}

save_selection_state() {
    state_set VGPU_SUPPORT "$VGPU_SUPPORT"
    state_set DRIVER_BRANCHES "$SUPPORTED_BRANCHES"
    state_set DRIVER_BRANCH "$DRIVER_BRANCH"
    state_set SELECTED_GPUS "$SELECTED_ADDRS"
    state_set NEEDS_SRIOV "$NEEDS_SRIOV"
    state_set NATIVE_OVERRIDES "$NATIVE_OVERRIDES"
    state_set DRIVER_FILE "$DRIVER_FILE"
}

load_selection_state() {
    VGPU_SUPPORT="$(state_get VGPU_SUPPORT)"
    SUPPORTED_BRANCHES="$(state_get DRIVER_BRANCHES)"
    SELECTED_ADDRS="$(state_get SELECTED_GPUS)"
    NEEDS_SRIOV="$(state_get NEEDS_SRIOV)"; NEEDS_SRIOV="${NEEDS_SRIOV:-false}"
    [[ "$NATIVE_OVERRIDES" == true ]] || { NATIVE_OVERRIDES="$(state_get NATIVE_OVERRIDES)"; NATIVE_OVERRIDES="${NATIVE_OVERRIDES:-false}"; }
    if [[ -z "$DRIVER_BRANCH$DRIVER_PATH$DRIVER_URL" ]]; then
        local saved_file
        DRIVER_BRANCH="$(state_get DRIVER_BRANCH)"
        saved_file="$(state_get DRIVER_FILE)"
        if [[ -n "$saved_file" && -f "$saved_file" ]]; then
            if catalog_get "$DRIVER_BRANCH" && [[ "$(host_version_from_filename "$saved_file")" != "$C_HOST" ]]; then
                log_warn "Ignoring saved driver file that does not match vGPU $DRIVER_BRANCH."
            else
                DRIVER_PATH="$saved_file"
            fi
        fi
    fi
    [[ -n "$FORCE_SUPPORT" && -z "$VGPU_SUPPORT" ]] && VGPU_SUPPORT="$FORCE_SUPPORT"
    if [[ -z "$VGPU_SUPPORT" ]]; then
        log_note "No saved GPU selection found; detecting GPUs again."
        detect_gpus
        select_gpus
    fi
}

offer_reboot() {
    printf '\n'
    log_info "$1"
    log_note "After the reboot run $0 again; it continues with step 2 automatically."
    if ask_yn "Reboot now?" y; then
        run "Rebooting" systemctl reboot
        exit 0
    fi
    log_note "Remember to reboot before continuing."
    exit 0
}

# ---------------------------------------------------------------------------
# Step 1: host preparation
# ---------------------------------------------------------------------------
step1() {
    local mode="$1" kernel_rc=0 sb_rc=0
    state_set MODE "$mode"
    state_set STEP 1

    configure_repositories
    run "Updating package lists" apt-get update || log_warn "apt-get update reported errors"
    if [[ "$mode" == new ]] && ask_yn "Run apt dist-upgrade now (recommended before installing)?" n; then
        run_or_die "Running dist-upgrade (this can take a while)" env DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y
    fi
    ensure_packages pciutils git build-essential dkms mdevctl curl unzip ca-certificates

    detect_gpus
    select_gpus
    [[ "$NEEDS_SRIOV" == true ]] && ensure_vgpu_helper
    [[ "$VGPU_SUPPORT" == Yes ]] && fetch_patches
    if [[ -z "$DRIVER_PATH$DRIVER_URL" ]]; then
        choose_driver_branch
    else
        obtain_driver   # derive branch/kernel limits from the given file
    fi

    ensure_kernel_for_branch "$C_MAXK" || kernel_rc=$?
    (( kernel_rc == 0 || kernel_rc == 2 )) || exit 1
    setup_secure_boot || sb_rc=$?
    (( sb_rc == 0 || sb_rc == 2 )) || exit 1

    configure_iommu
    configure_modules
    configure_passthrough
    if [[ "$VGPU_SUPPORT" == Yes ]]; then
        install_vgpu_unlock
    elif [[ "$NATIVE_OVERRIDES" == true ]]; then
        install_vgpu_unlock overrides-only
    fi
    run_or_die "Updating initramfs" update-initramfs -u -k all

    save_selection_state
    state_set STEP 2

    if [[ "$mode" == upgrade && "$VFIO_CHANGED" == false && $kernel_rc -eq 0 && $sb_rc -eq 0 ]] && iommu_active; then
        log_info "No reboot needed; continuing with the driver installation."
        step2
        return
    fi
    offer_reboot "Step 1 completed."
}

# ---------------------------------------------------------------------------
# Step 2: driver installation
# ---------------------------------------------------------------------------
step2() {
    log_info "Step 2: installing the NVIDIA vGPU host driver"
    load_selection_state

    if iommu_active; then
        log_info "IOMMU is active"
    else
        log_warn "IOMMU is not active. Enable VT-d/AMD-Vi (and SR-IOV/Above 4G decoding) in the BIOS."
        log_hint "Kernel command line: $(cat /proc/cmdline 2>/dev/null)"
        ask_yn "Continue anyway?" n || exit 1
    fi

    if secure_boot_enabled && ! mokutil --test-key "$MOK_CERT" 2>/dev/null | grep_q -i 'already enrolled'; then
        log_error "Secure Boot is enabled but the module signing key is not enrolled."
        log_hint "Run step 1 again ($0 --step 1) and confirm the MOK enrollment screen after reboot."
        exit 1
    fi

    [[ "$VGPU_SUPPORT" == Yes ]] && { [[ -d "$PATCH_DIR" ]] || fetch_patches; }
    if [[ -z "$DRIVER_PATH$DRIVER_URL$DRIVER_BRANCH" ]]; then
        choose_driver_branch
    fi
    obtain_driver

    if [[ -n "$C_MAXK" && "$SKIP_KERNEL_CHECK" != true ]] && ! version_ge "$C_MAXK" "$(kernel_series "$RUNNING_KERNEL")"; then
        log_error "Running kernel $RUNNING_KERNEL is newer than vGPU $DRIVER_BRANCH supports ($C_MAXK)."
        log_hint "Did you reboot into the pinned kernel? Check: proxmox-boot-tool kernel list"
        log_hint "Or pick a newer driver release, or use --skip-kernel-check to try anyway."
        exit 1
    fi
    ensure_headers_for "$RUNNING_KERNEL"

    if [[ ! -f "$VGPU_UNLOCK_LIB" && "$DRY_RUN" != true ]]; then
        if [[ "$VGPU_SUPPORT" == Yes ]]; then
            install_vgpu_unlock
        elif [[ "$NATIVE_OVERRIDES" == true ]]; then
            install_vgpu_unlock overrides-only
        fi
    fi

    state_set STEP 2
    install_driver
    activate_and_verify_driver
    state_set DRIVER_BRANCH "$DRIVER_BRANCH"
    state_set STEP "done"

    print_guest_driver_info
    [[ -n "${GUEST_DRIVERS_MODE:-}" ]] && { download_guest_drivers || log_warn "Some guest drivers could not be downloaded from the mirror."; }
    printf '\n'
    log_info "Installation finished."
    log_hint "List the vGPU profiles with: mdevctl types"
    if [[ "$NEEDS_SRIOV" == true ]]; then
        log_hint "SR-IOV GPU: give each VM its own virtual function (not the physical function), e.g.:"
        log_hint "  qm set <vmid> -hostpci0 <VF address, e.g. 01:00.4>,mdev=nvidia-<type>"
        log_hint "Tip: create a PCI resource mapping with all VFs (Datacenter -> Resource Mappings) so VMs pick a free one."
    else
        log_hint "Then in the Proxmox UI: VM -> Hardware -> Add -> PCI Device -> select the GPU and an MDev type."
    fi
    log_hint "Windows guests: disable 'Fast Startup' (powercfg -h off), it breaks vGPU after shutdown."
    [[ "$VGPU_SUPPORT" == Yes || "$NATIVE_OVERRIDES" == true ]] && log_hint "Profile overrides (frame rate limiter, resolution, VRAM): $PROFILE_OVERRIDE"

    if ask_yn "Set up the licensing server (FastAPI-DLS) on this host?" n; then
        install_licensing
    fi
    log_note "A reboot is recommended to make sure everything loads cleanly."
}

download_only() {
    detect_gpus
    if ((${#GPU_ADDR[@]})); then select_gpus; else SUPPORTED_BRANCHES=""; fi
    [[ "$VGPU_SUPPORT" == Yes ]] && fetch_patches
    [[ -n "$DRIVER_PATH$DRIVER_URL" ]] || choose_driver_branch
    obtain_driver
    log_info "Driver ready: $DRIVER_FILE"
    [[ -n "${GUEST_DRIVERS_MODE:-}" ]] && { download_guest_drivers || log_warn "Some guest drivers could not be downloaded from the mirror."; }
    return 0
}

download_guest_drivers_interactive() {
    local mode
    MIRROR_MODE=true
    mode="$(ask "Download which guest drivers from the unofficial mirror? linux, windows or both" "both")"
    GUEST_DRIVERS_MODE="$mode"
    [[ "$GUEST_DRIVERS_MODE" == linux || "$GUEST_DRIVERS_MODE" == windows || "$GUEST_DRIVERS_MODE" == both ]] \
        || die "Choose linux, windows or both."
    load_selection_state
    obtain_driver
    download_guest_drivers || log_warn "Some guest drivers could not be downloaded from the mirror."
}

main_menu() {
    local saved_step
    saved_step="$(state_get STEP)"
    if [[ -z "$STEP" && "$saved_step" == 2 && -z "$ACTION" ]]; then
        log_info "A previous step 1 was completed; continuing with step 2."
        log_hint "(Run with --step 1 to start over.)"
        STEP=2
    fi
    case "$STEP" in
        1) step1 new; return ;;
        2) step2; return ;;
    esac

    echo "Select an option:"
    echo
    echo "  1) New vGPU installation"
    echo "  2) Upgrade or change the vGPU driver"
    echo "  3) Remove vGPU installation"
    echo "  4) Download a vGPU driver only"
    echo "  5) Licensing server (install / reinstall / remove)"
    echo "  6) Set up a per-VM vGPU hookscript (custom vgpu_params)"
    echo "  7) Write a diagnostics report"
    echo "  8) Exit"
    echo "  9) Experimental merged-driver builder"
    echo " 10) Remove old unused Proxmox kernel packages"
    echo " 11) Download guest drivers from the community mirror"
    echo
    case "$(ask "Enter your choice" 1)" in
        1) step1 new ;;
        2) step1 upgrade ;;
        3) uninstall_all ;;
        4) download_only ;;
        5) licensing_menu ;;
        6) setup_hookscript ;;
        7) run_diagnostics ;;
        8) exit 0 ;;
        9) run_merged_driver ;;
        10) cleanup_old_kernels ;;
        11) download_guest_drivers_interactive ;;
        *) die "Invalid choice" ;;
    esac
}

main() {
    parse_args "$@"
    case "${ACTION:-}" in
        list-drivers) list_drivers; exit 0 ;;
        list-merged-drivers) merged_list; exit 0 ;;
        lookup-gpu)   gpu_lookup "$LOOKUP_ID" || { echo "Device $LOOKUP_ID not in database"; exit 1; }; exit 0 ;;
    esac
    if [[ $EUID -ne 0 && "$DRY_RUN" != true ]]; then
        die "This script must be run as root."
    fi
    [[ "$DRY_RUN" == true ]] || { mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"; touch "$LOG_FILE"; }
    detect_system
    migrate_legacy_config
    banner
    [[ "$DRY_RUN" == true ]] && log_note "Dry run: nothing will be changed."

    case "${ACTION:-}" in
        diagnose)  run_diagnostics ;;
        licensing) licensing_menu ;;
        uninstall) uninstall_all ;;
        backup-mok) backup_secure_boot_keys || exit 1 ;;
        cleanup-kernels) cleanup_old_kernels ;;
        merged-driver) run_merged_driver ;;
        *)         main_menu ;;
    esac
}

main "$@"
