# shellcheck shell=bash
# Experimental, explicitly opt-in browser fallback for download challenges. The browser runs in
# a separate Alpine LXC; its FastAPI/noVNC endpoints are not trusted as a general download proxy.

LXC_BROWSER_CTID_BASE="${LXC_BROWSER_CTID_BASE:-9000}"
LXC_BROWSER_POLL_ATTEMPTS="${LXC_BROWSER_POLL_ATTEMPTS:-300}"
LXC_BROWSER_POLL_INTERVAL="${LXC_BROWSER_POLL_INTERVAL:-2}"
LXC_BROWSER_HOSTNAME="vgpu-browser"
LXC_BROWSER_NO_SANDBOX="${LXC_BROWSER_NO_SANDBOX:-0}"
LXC_FALLBACK_MODE="${LXC_FALLBACK_MODE:-false}"

_lxc_browser_ready() {
    pct exec "$1" -- curl -fsS --max-time 3 http://127.0.0.1:6081/health >/dev/null 2>&1
}

_lxc_browser_find() {
    local ctid i
    for ((i = 0; i < 10; i++)); do
        ctid=$((LXC_BROWSER_CTID_BASE + i))
        if pct config "$ctid" 2>/dev/null | grep_q "^hostname:[[:space:]]*$LXC_BROWSER_HOSTNAME\$"; then
            echo "$ctid"
            return 0
        fi
    done
    return 1
}

_lxc_browser_wait_ready() {
    local ctid="$1" i
    for ((i = 0; i < 60; i++)); do
        _lxc_browser_ready "$ctid" && return 0
        sleep 1
    done
    return 1
}

_lxc_browser_create() {
    local template template_storage="${LXC_BROWSER_TEMPLATE_STORAGE:-local}" storage="${LXC_BROWSER_STORAGE:-local-lvm}"
    local bridge="${LXC_BROWSER_BRIDGE:-vmbr0}" rootfs="${LXC_BROWSER_ROOTFS_SIZE:-6}" ctid="$1" vnc_pass
    ensure_packages python3 openssl
    template="$(pveam available --section system 2>/dev/null | awk '/alpine/ && /amd64/ {print $2; exit}')"
    [[ -n "$template" ]] || { log_error "No Alpine amd64 LXC template is available via pveam."; return 1; }
    if ! pveam list "$template_storage" 2>/dev/null | awk '{print $1}' | grep -Fxq "${template_storage}:vztmpl/$template"; then
        run_or_die "Downloading LXC template $template" pveam download "$template_storage" "$template"
    fi
    local root_password
    root_password="$(openssl rand -hex 16)"
    if [[ -n "${DRY_RUN:-}" && "$DRY_RUN" == true ]]; then
        log_note "[dry-run] would create unprivileged browser LXC $ctid ($LXC_BROWSER_HOSTNAME)"
        return 0
    fi
    run_or_die "Creating isolated browser LXC $ctid" pct create "$ctid" "${template_storage}:vztmpl/$template" \
        --hostname "$LXC_BROWSER_HOSTNAME" --password "$root_password" --unprivileged 1 \
        --features nesting=1,keyctl=1 --rootfs "${storage}:${rootfs}" --cores 2 --memory 2048 --swap 512 \
        --net0 "name=eth0,bridge=${bridge},ip=dhcp,type=veth" --onboot 0 --start 0
    run_or_die "Starting browser LXC $ctid" pct start "$ctid"
    local i
    for ((i = 0; i < 60; i++)); do
        pct exec "$ctid" -- sh -c 'ip -4 -o addr show dev eth0 2>/dev/null | grep -q "inet "' >/dev/null 2>&1 && break
        sleep 1
    done
    pct exec "$ctid" -- sh -c 'cat > /tmp/vgpu-browser-api.py' < "$SCRIPT_DIR/tools/browser-lxc/browser_api.py" || return 1
    pct exec "$ctid" -- sh -c 'cat > /tmp/vgpu-browser-supervisor.sh' < "$SCRIPT_DIR/tools/browser-lxc/supervisor.sh" || return 1
    pct exec "$ctid" -- sh -c 'cat > /tmp/vgpu-browser-provision.sh' < "$SCRIPT_DIR/tools/browser-lxc/provision.sh" || return 1
    run_or_die "Provisioning browser LXC $ctid" pct exec "$ctid" -- sh /tmp/vgpu-browser-provision.sh
    vnc_pass="$(openssl rand -hex 12)"
    printf 'VNC_PASSWORD=%s\nBROWSER_NO_SANDBOX=%s\nBROWSER_ALLOWED_HOSTS=%s\n' \
        "$vnc_pass" "$LXC_BROWSER_NO_SANDBOX" "${LXC_BROWSER_ALLOWED_HOSTS:-alist.homelabproject.cc}" \
        | pct exec "$ctid" -- sh -c 'umask 077; cat > /etc/vgpu-browser.env' || return 1
    pct exec "$ctid" -- sh -c 'set -a; . /etc/vgpu-browser.env; set +a; mkdir -p /var/log/vgpu-browser; nohup /usr/local/bin/vgpu-browser-supervisor.sh >/var/log/vgpu-browser-supervisor.log 2>&1 &' || return 1
    umask 077
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$vnc_pass" > "$STATE_DIR/lxc-browser-vnc.pass"
    _lxc_browser_wait_ready "$ctid" || {
        log_error "Browser API in LXC $ctid did not become ready."
        log_hint "Inspect: pct exec $ctid -- tail -n 50 /var/log/vgpu-browser-supervisor.log"
        return 1
    }
    log_info "Browser LXC $ctid is ready. VNC password is in $STATE_DIR/lxc-browser-vnc.pass"
    log_hint "noVNC listens only on 127.0.0.1:6080 inside LXC $ctid (not on the network); use an SSH tunnel or the container console for manual challenges."
}

_lxc_browser_ensure() {
    local ctid
    if ctid="$(_lxc_browser_find)"; then
        if ! pct status "$ctid" 2>/dev/null | grep_q 'status: running'; then
            run_or_die "Starting browser LXC $ctid" pct start "$ctid"
        fi
        _lxc_browser_ready "$ctid" || {
            log_warn "Browser LXC $ctid exists but its API is not reachable."
            return 1
        }
        echo "$ctid"
        return 0
    fi
    local i
    for ((i = 0; i < 10; i++)); do
        ctid=$((LXC_BROWSER_CTID_BASE + i))
        if ! pct status "$ctid" >/dev/null 2>&1; then
            _lxc_browser_create "$ctid" >&2 || return 1
            echo "$ctid"
            return 0
        fi
    done
    log_error "No free CTID in range $LXC_BROWSER_CTID_BASE..$((LXC_BROWSER_CTID_BASE + 9))."
    return 1
}

# Download one URL through the browser LXC and copy it back to host path dest.
# For executable/root-consumed files the caller must pass the expected SHA256 (4th argument).
lxc_browser_download() {
    local url="$1" dest="$2" display_name="${3:-download}" expected_sha="${4:-}" ctid response filename encoded qname attempt info status part
    if [[ "${DRY_RUN:-false}" == true ]]; then
        log_note "[dry-run] would use an isolated browser LXC to download $display_name"
        return 0
    fi
    for cmd in pct pveam openssl python3; do
        have "$cmd" || { log_error "Browser fallback needs $cmd on the Proxmox host."; return 1; }
    done
    ctid="$(_lxc_browser_ensure)" || return 1
    encoded="$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$url")"
    if ! response="$(pct exec "$ctid" -- curl -fsS --max-time 15 "http://127.0.0.1:6081/api/download?url=$encoded" 2>/dev/null)"; then
        log_error "Browser API in LXC $ctid rejected the download request."
        return 1
    fi
    filename="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("filename", ""))' <<<"$response" 2>/dev/null || true)"
    [[ -n "$filename" && "$filename" != */* && "$filename" != "." && "$filename" != ".." ]] || {
        log_error "Browser API returned an unsafe or missing filename."
        return 1
    }
    qname="$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$filename")"
    part="$dest.part"
    mkdir -p "$(dirname "$dest")"
    for ((attempt = 1; attempt <= LXC_BROWSER_POLL_ATTEMPTS; attempt++)); do
        info="$(pct exec "$ctid" -- curl -fsS --max-time 8 "http://127.0.0.1:6081/api/check?filename=$qname" 2>/dev/null || true)"
        status="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("status", ""))' <<<"$info" 2>/dev/null || true)"
        if [[ "$status" == ready ]]; then
            rm -f "$part"
            if ! pct pull "$ctid" "/home/user/Downloads/$filename" "$part" >/dev/null 2>&1; then
                rm -f "$part"
                log_error "Could not copy $filename back from browser LXC $ctid."
                return 1
            fi
            if [[ ! -s "$part" ]] || LC_ALL=C head -c 8192 "$part" | grep -aEiq '<!doctype[[:space:]]+html|<html([[:space:]>])|CrowdSec'; then
                rm -f "$part"
                log_error "Browser fallback downloaded an empty or HTML challenge file instead of $display_name."
                return 1
            fi
            if [[ -n "$expected_sha" ]]; then
                if ! verify_sha256_file "$part" "$expected_sha"; then
                    rm -f "$part"
                    pct exec "$ctid" -- rm -f -- "/home/user/Downloads/$filename" >/dev/null 2>&1 || true
                    log_error "Browser fallback file does not match the pinned SHA256; refusing to use it."
                    return 1
                fi
            fi
            mv -f "$part" "$dest"
            pct exec "$ctid" -- rm -f -- "/home/user/Downloads/$filename" >/dev/null 2>&1 || true
            log_info "Browser fallback saved $display_name to $dest"
            return 0
        fi
        [[ "$LXC_BROWSER_POLL_INTERVAL" == 0 ]] || sleep "$LXC_BROWSER_POLL_INTERVAL"
    done
    rm -f "$part"
    log_error "Timed out waiting for the browser LXC to download $display_name."
    log_hint "Complete a challenge manually via noVNC, or download from the NVIDIA portal and pass --file."
    return 1
}

# Called by mirror_download_asset after an HTML challenge. Prompts unless --lxc-fallback was given.
lxc_browser_fallback() {
    local url="$1" dest="$2" name="${3:-download}" expected_sha="${4:-}"
    if [[ "${LXC_FALLBACK_MODE:-false}" != true ]]; then
        [[ "${ASSUME_YES:-false}" != true ]] || return 1
        ask_yn "Direct download returned a challenge page. Try the isolated browser-LXC fallback?" n || return 1
    fi
    log_warn "Starting the experimental browser-LXC fallback for $name."
    lxc_browser_download "$url" "$dest" "$name" "$expected_sha"
}
