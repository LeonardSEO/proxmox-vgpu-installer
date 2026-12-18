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
            kernel) [[ "$2" == list ]] && printf '%b\n' "${MOCK_PBT_KERNEL_LIST:-Manually selected kernels:}" ;;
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
    apt-get)
        if [[ "$1" == -s && "$2" == autoremove ]]; then
            printf '%b' "${MOCK_APT_AUTOREMOVE:-}"
        fi
        exit 0 ;;
    dpkg)
        # pretend everything is installed unless listed in MOCK_MISSING
        if [[ "$1" == -s ]]; then
            [[ " ${MOCK_MISSING:-} " == *" $2 "* ]] && exit 1
            exit 0
        fi
        [[ "$1" == --print-architecture ]] && echo amd64 ;;
    dpkg-query) exit 0 ;;
    systemctl)
        if [[ "$1" == is-active && "${MOCK_MANAGER_INACTIVE:-}" == true ]]; then exit 3; fi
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
    nvidia-smi)
        if [[ -n "${MOCK_SMI_ERROR:-}" ]]; then echo "$MOCK_SMI_ERROR" >&2; exit 1; fi
        echo "Driver Version: mock" ;;
    mdevctl) [[ "$1" == types ]] && echo "${MOCK_TYPES-  nvidia-259}" ;;
    curl)
        # Healthcheck responses (pinned CA HTTPS endpoint).
        if [[ "$*" == *"/-/health"* ]]; then
            [[ "${MOCK_HEALTH_RC:-0}" == 0 ]] && echo '{"status":"ok"}'
            exit "${MOCK_HEALTH_RC:-0}"
        fi
        # Mirror/file downloads: -o <path> <url>.
        out=""
        prev=""
        for arg in "$@"; do
            if [[ "$prev" == "-o" || "$prev" == "--output" ]]; then out="$arg"; fi
            prev="$arg"
        done
        if [[ -n "$out" ]]; then
            case "${MOCK_CURL_MODE:-ok}" in
                html) printf '<!doctype html><html><title>CrowdSec Challenge</title></html>\n' >"$out" ;;
                fail) exit 22 ;;
                empty) : >"$out" ;;
                fixture) cp "${MOCK_CURL_FIXTURE:?}" "$out" ;;
                *) printf '%s\n' "${MOCK_CURL_CONTENT:-mock driver content}" >"$out" ;;
            esac
        fi
        exit 0 ;;
    pveam)
        case "$1" in
            available) echo "system alpine-3.20-default_20240912_amd64.tar.xz" ;;
            list) echo "local:vztmpl/alpine-3.20-default_20240912_amd64.tar.xz" ;;
        esac
        exit 0 ;;
    pct)
        pctdir="${MOCK_PCT_DIR:-/tmp/mock-pct}"
        mkdir -p "$pctdir"
        case "$1" in
            config)
                [[ -f "$pctdir/$2.config" ]] || exit 1
                cat "$pctdir/$2.config" ;;
            status)
                [[ -f "$pctdir/$2.config" ]] || exit 1
                echo "status: running" ;;
            create)
                printf 'hostname: vgpu-browser\n' >"$pctdir/$2.config" ;;
            exec)
                cmd="${*:4}"
                if [[ "$cmd" == *"/health"* ]]; then echo ok
                elif [[ "$cmd" == *"/api/download"* ]]; then echo '{"ok":true,"filename":"guest-driver.run","pid":1}'
                elif [[ "$cmd" == *"/api/check"* ]]; then echo '{"exists":true,"status":"ready","size":12}'
                elif [[ "$cmd" == *"ip -4"* ]]; then echo '2: eth0    inet 192.0.2.10/24 scope global eth0'
                fi ;;
            pull)
                if [[ -n "${MOCK_PCT_PULL_SOURCE:-}" ]]; then cp "$MOCK_PCT_PULL_SOURCE" "$4"; else printf 'mock downloaded driver\n' >"$4"; fi ;;
        esac
        exit 0 ;;
    *) exit 0 ;;
esac
exit 0
