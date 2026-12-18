# shellcheck shell=bash
# Optional downloads from the unofficial community Alist mirror. Never used unless --mirror
# was given; NVIDIA's Licensing Portal remains the default and official source.

MIRROR_API_BASE="${MIRROR_API_BASE:-https://alist.homelabproject.cc/api/fs/list}"
MIRROR_DL_BASE="${MIRROR_DL_BASE:-https://alist.homelabproject.cc/p/foxipan/vGPU}"
export MIRROR_API_BASE MIRROR_DL_BASE
MIRROR_MODE="${MIRROR_MODE:-false}"
GUEST_DRIVERS_MODE="${GUEST_DRIVERS_MODE:-}"

mirror_resolve_host() {
    ensure_packages python3
    python3 -I "$SCRIPT_DIR/tools/mirror_resolve.py" host "$1" "$2" 2>/dev/null
}

mirror_resolve_guest() {
    ensure_packages python3
    python3 -I "$SCRIPT_DIR/tools/mirror_resolve.py" guest "$1" "$2" "$3" "$4" 2>/dev/null
}

# verify_sha256_file <file> <expected-sha256>
# An empty or malformed hash is always a failure (fail closed).
verify_sha256_file() {
    local file="$1" expected="${2,,}" actual
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        log_error "Missing or invalid SHA256 for $(basename "$file") (need exactly 64 hex characters)."
        return 1
    fi
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        log_error "SHA256 mismatch for $file (expected $expected, got $actual)"
        return 1
    fi
    return 0
}

# mirror_download_asset <url> <destination> [kind] [expected-sha256]
# A kind=run asset must have a pinned SHA256 and is never accepted without a match. A zip is
# checked after extraction by its caller (the pinned hash is for the extracted *-vgpu-kvm.run).
mirror_download_asset() {
    local url="$1" dest="$2" kind="${3:-asset}" expected_sha="${4:-}" part base
    base="$(basename "$dest")"
    part="$dest.part"
    if [[ "$kind" == run && -z "$expected_sha" ]]; then
        log_error "Refusing to download or use $base as root without a pinned SHA256 (use --sha256 or add the catalog column)."
        return 1
    fi
    if [[ "$DRY_RUN" == true ]]; then
        log_note "[dry-run] would download $base from the unofficial mirror: $url"
        return 0
    fi
    ensure_packages curl
    mkdir -p "$(dirname "$dest")"
    rm -f "$part"
    log_warn "Downloading $base from the unofficial community mirror (not an NVIDIA server)."
    if ! run "Downloading $base from community mirror" curl -fL --retry 3 --connect-timeout 20 --proto '=https' -o "$part" "$url"; then
        rm -f "$part"
        log_error "Mirror download failed: $url"
        return 1
    fi
    if [[ ! -s "$part" ]]; then
        rm -f "$part"
        log_error "Mirror returned an empty file for $base"
        return 1
    fi
    if LC_ALL=C head -c 8192 "$part" | grep -aEiq '<!doctype[[:space:]]+html|<html([[:space:]>])|CrowdSec'; then
        rm -f "$part"
        log_error "The mirror returned an HTML page/challenge instead of $base."
        if declare -F lxc_browser_fallback >/dev/null 2>&1 && lxc_browser_fallback "$url" "$dest" "$base" "$expected_sha"; then
            return 0
        fi
        log_hint "Retry later, download manually from the NVIDIA Licensing Portal, or use --file/--url."
        return 1
    fi
    mv -f "$part" "$dest"
    if [[ -n "$expected_sha" ]]; then
        verify_sha256_file "$dest" "$expected_sha" || { rm -f "$dest"; return 1; }
    fi
    return 0
}

# Download optional guest drivers requested with --guest-drivers. Availability depends on the
# release layout on the mirror; a missing asset is reported and never fails the host install.
download_guest_drivers() {
    local branch="${DRIVER_BRANCH:-}" host="${C_HOST:-}" mode="${GUEST_DRIVERS_MODE:-}"
    local kind expected spec url name dest rc=0
    [[ -n "$mode" ]] || return 0
    if [[ "${MIRROR_MODE:-false}" != true ]]; then
        log_warn "--guest-drivers requires --mirror (downloads come from the unofficial mirror)."
        return 1
    fi
    if [[ -z "$branch" || -z "$host" ]]; then
        log_warn "Cannot download guest drivers: no selected vGPU release/host version is known."
        return 1
    fi
    for kind in linux windows; do
        [[ "$mode" == both || "$mode" == "$kind" ]] || continue
        if [[ "$kind" == linux ]]; then
            expected="${C_GUEST_LINUX:-}"
        else
            expected="${C_GUEST_WIN:-}"
        fi
        if [[ -z "$expected" ]]; then
            log_warn "No $kind guest driver version is known for vGPU $branch."
            rc=1
            continue
        fi
        spec="$(mirror_resolve_guest "$branch" "$host" "$kind" "$expected" || true)"
        if [[ -z "$spec" ]]; then
            log_warn "The mirror has no separate $kind guest driver for vGPU $branch (version $expected)."
            log_hint "Use the NVIDIA Licensing Portal package or the mirror's full package zip."
            rc=1
            continue
        fi
        IFS='|' read -r url name <<<"$spec"
        name="${name##*/}"
        [[ -n "$name" ]] || name="guest-driver-$kind"
        dest="$WORK_DIR/guest-drivers/$branch/$name"
        if mirror_download_asset "$url" "$dest" asset; then
            log_info "Guest driver saved: $dest"
        else
            rc=1
        fi
    done
    return "$rc"
}
