#!/usr/bin/env bash
# Generic command mock. Behaviour is controlled by MOCK_* environment variables.
# Every call is appended to $MOCK_LOG.
name="$(basename "$0")"
printf '%s %s\n' "$name" "$*" >>"${MOCK_LOG:-/tmp/mock.log}"

case "$name" in
    pveversion)
        echo "pve-manager/${MOCK_PVE:-9.1.2}/abcdef (running kernel: ${MOCK_KERNEL:-6.14.11-4-pve})" ;;
    uname)
        case "$1" in
            -r) echo "${MOCK_KERNEL:-6.14.11-4-pve}" ;;
            -m) echo "${MOCK_ARCH:-x86_64}" ;;
            *) /bin/uname "$@" ;;
        esac ;;
    findmnt)
        # findmnt -n -o FSTYPE|SOURCE /
        if [[ "$*" == *FSTYPE* ]]; then echo "${MOCK_ROOTFS:-ext4}"; else echo "rpool/ROOT/pve-1"; fi ;;
    zpool)
        # zpool get -H -o value feature@<name> <pool>
        [[ "$1" == get ]] && echo "${MOCK_ZPOOL_FEATURE:-disabled}" ;;
    lspci)
        if [[ "$1" == -nns ]]; then echo "$2 mock"; else printf '%b' "${MOCK_LSPCI:-}"; fi ;;
    proxmox-boot-tool)
        case "$1" in
            status) echo "${MOCK_PBT_STATUS:-}" ;;
            kernel) [[ "$2" == list ]] && echo "Manually selected kernels:" ;;
        esac ;;
    mokutil)
        case "$1" in
            --sb-state) echo "${MOCK_SB:-SecureBoot disabled}" ;;
            --test-key) echo "${MOCK_MOK_TEST:-$2 is not enrolled}" ;;
        esac ;;
    apt-cache)
        case "$1" in
            pkgnames) printf '%b' "${MOCK_APT_PKGNAMES:-}" ;;
            show) exit 0 ;;
        esac ;;
    dpkg)
        # pretend everything is installed unless listed in MOCK_MISSING
        if [[ "$1" == -s ]]; then
            [[ " ${MOCK_MISSING:-} " == *" $2 "* ]] && exit 1
            exit 0
        fi
        [[ "$1" == --print-architecture ]] && echo amd64 ;;
    dpkg-query) exit 0 ;;
    systemctl)
        if [[ "$1" == list-unit-files ]]; then
            for u in ${MOCK_UNITS:-nvidia-vgpu-mgr.service}; do
                [[ "$u" == "$2" ]] && echo "$u disabled enabled"
            done
        fi
        exit 0 ;;
    git)
        # git clone --depth 1 <repo> <dir>
        if [[ "$1" == clone ]]; then
            dir="${*: -1}"
            mkdir -p "$dir/.git"
            if [[ "$dir" == *vgpu-proxmox* ]]; then
                for p in ${MOCK_PATCHES:-535.230.02 550.163.02 570.172.07 580.65.05}; do : >"$dir/$p.patch"; done
            else
                : >"$dir/Cargo.toml"
            fi
        fi
        exit 0 ;;
    cargo)
        mkdir -p /opt/vgpu_unlock-rs/target/release
        : >/opt/vgpu_unlock-rs/target/release/libvgpu_unlock_rs.so ;;
    nvidia-smi) echo "Driver Version: mock" ;;
    mdevctl) [[ "$1" == types ]] && echo "  nvidia-259" ;;
    *) exit 0 ;;
esac
exit 0
