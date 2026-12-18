# shellcheck shell=bash
# Common helpers: logging, prompts, command execution, persistent state.

: "${DEBUG:=false}"
: "${DRY_RUN:=false}"
: "${ASSUME_YES:=false}"
: "${STATE_DIR:=/var/lib/proxmox-vgpu-installer}"
: "${LOG_FILE:=/var/log/proxmox-vgpu-installer.log}"
STATE_FILE="$STATE_DIR/state"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m' GREEN=$'\033[0;32m' YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m' GRAY=$'\033[0;37m' NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' GRAY='' NC=''
fi

_log_file() {
    [[ "$DRY_RUN" == true ]] && return 0
    printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >>"$LOG_FILE" 2>/dev/null || true
}

log_info()  { printf '%s\n' "${GREEN}[+]${NC} $*"; _log_file INFO "$*"; }
log_note()  { printf '%s\n' "${YELLOW}[-]${NC} $*"; _log_file NOTE "$*"; }
log_warn()  { printf '%s\n' "${YELLOW}[!]${NC} $*" >&2; _log_file WARN "$*"; }
log_error() { printf '%s\n' "${RED}[!]${NC} $*" >&2; _log_file ERROR "$*"; }
log_hint()  { printf '%s\n' "${GRAY}    $*${NC}"; }
die()       { log_error "$*"; exit 1; }

# run <description> <command> [args...]
# Runs a command without eval. Output goes to the log file unless --debug is set.
run() {
    local desc="$1"; shift
    log_info "$desc"
    _log_file CMD "$*"
    if [[ "$DRY_RUN" == true ]]; then
        printf '%s    [dry-run]' "$GRAY"; printf ' %q' "$@"; printf '%s\n' "$NC"
        return 0
    fi
    if [[ "$DEBUG" == true ]]; then
        "$@" 2>&1 | tee -a "$LOG_FILE"
        return "${PIPESTATUS[0]}"
    fi
    "$@" >>"$LOG_FILE" 2>&1
}

# run_or_die <description> <command> [args...]
run_or_die() {
    local desc="$1"
    run "$@" || die "$desc failed. See $LOG_FILE (or re-run with --debug)."
}

# write_file <path> [mode]  - content from stdin; honours --dry-run
write_file() {
    local path="$1" mode="${2:-0644}" content
    content="$(cat)"
    if [[ "$DRY_RUN" == true ]]; then
        printf '%s    [dry-run] write %s:%s\n' "$GRAY" "$path" "$NC"
        printf '%s\n' "$content" | sed "s/^/        /"
        return 0
    fi
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" >"$path"
    chmod "$mode" "$path"
}

# ensure_line <file> <line> - append line if not already present (exact match)
ensure_line() {
    local file="$1" line="$2"
    if [[ -f "$file" ]] && grep -Fxq -- "$line" "$file"; then
        return 1
    fi
    if [[ "$DRY_RUN" == true ]]; then
        printf '%s    [dry-run] append to %s: %s%s\n' "$GRAY" "$file" "$line" "$NC"
        return 0
    fi
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$line" >>"$file"
}

# ask_yn <question> [default y|n]  -> returns 0 for yes
ask_yn() {
    local question="$1" default="${2:-n}" reply hint
    [[ "$default" == y ]] && hint="Y/n" || hint="y/N"
    if [[ "$ASSUME_YES" == true ]]; then
        printf '%s\n' "${BLUE}[?]${NC} $question ($hint): ${default} (--yes)"
        [[ "$default" == y ]]
        return
    fi
    while true; do
        read -r -p "${BLUE}[?]${NC} $question ($hint): " reply || reply=""
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *) log_warn "Please answer y or n." ;;
        esac
    done
}

# ask <question> <default>  -> prints answer
ask() {
    local question="$1" default="${2:-}" reply
    if [[ "$ASSUME_YES" == true ]]; then
        printf '%s\n' "$default"
        return
    fi
    read -r -p "${BLUE}[?]${NC} $question${default:+ [$default]}: " reply || reply=""
    printf '%s\n' "${reply:-$default}"
}

# version_ge <a> <b>  -> a >= b (dotted versions)
version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]
}

# kernel_series 6.8.12-9-pve -> 6.8
kernel_series() {
    local v="${1%%-*}"
    awk -F. '{print $1"."$2}' <<<"$v"
}

have() { command -v "$1" >/dev/null 2>&1; }

# grep_q: quiet grep that drains its input (grep -q in a pipeline races with pipefail)
grep_q() { grep "$@" >/dev/null; }

# ensure_packages pkg... - install missing Debian packages
ensure_packages() {
    local missing=() pkg
    for pkg in "$@"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    ((${#missing[@]} == 0)) && return 0
    run_or_die "Installing packages: ${missing[*]}" \
        env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

# ---------------------------------------------------------------------------
# Persistent state (fixes #3: state no longer depends on the current directory)
# ---------------------------------------------------------------------------
state_get() {
    local key="$1"
    [[ -f "$STATE_FILE" ]] || return 0
    sed -n "s/^${key}=//p" "$STATE_FILE" | tail -n1
}

state_set() {
    local key="$1" value="$2" tmp
    [[ "$value" == *$'\n'* ]] && die "Refusing to store multi-line state value for $key"
    if [[ "$DRY_RUN" == true ]]; then
        printf '%s    [dry-run] state %s=%s%s\n' "$GRAY" "$key" "$value" "$NC"
        return 0
    fi
    mkdir -p "$STATE_DIR"
    tmp="$(mktemp "$STATE_DIR/.state.XXXXXX")"
    if [[ -f "$STATE_FILE" ]]; then
        grep -v "^${key}=" "$STATE_FILE" >"$tmp" || true
    fi
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
    mv "$tmp" "$STATE_FILE"
}

state_clear() {
    [[ "$DRY_RUN" == true ]] && return 0
    rm -f "$STATE_FILE"
}

# Older releases wrote config.txt into $PWD or $HOME. Import it once.
migrate_legacy_config() {
    local candidate dir
    [[ -f "$STATE_FILE" ]] && return 0
    for dir in "$SCRIPT_DIR" "$PWD" "${HOME:-/root}" /root; do
        candidate="$dir/config.txt"
        [[ -f "$candidate" ]] || continue
        log_note "Importing legacy state from $candidate"
        local key value
        while IFS='=' read -r key value; do
            case "$key" in
                STEP|VGPU_SUPPORT) [[ "$value" =~ ^[A-Za-z0-9]+$ ]] && state_set "$key" "$value" ;;
                DRIVER_VERSION) [[ "$value" =~ ^[0-9.,\;]+$ ]] && state_set DRIVER_BRANCHES "${value//,/;}" ;;
            esac
        done <"$candidate"
        [[ "$DRY_RUN" == true ]] || mv "$candidate" "$candidate.migrated"
        return 0
    done
}
