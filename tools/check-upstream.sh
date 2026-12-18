#!/usr/bin/env bash
# Compare data/drivers.tsv with upstream sources and print what is missing or outdated.
# Used by the weekly CI job; also handy before a release. Needs curl and python3.
#   - NVIDIA "Linux with KVM" release notes: every vGPU release, host version and guest versions
#   - Proxmox wiki: kernel series each release was tested with
#   - polloloco/vgpu-proxmox: vgpu_unlock patches
#   - anomixer gpu_info.db: GPU device IDs that are missing locally
# Output lines starting with "::warning::" are shown as annotations on GitHub.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="${CATALOG:-$ROOT/data/drivers.tsv}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
issues=0
warn() { echo "::warning::$*"; issues=$((issues + 1)); }

text_of() {   # strip HTML to plain text
    python3 -I -c 'import html,re,sys; print(html.unescape(re.sub(r"\s+"," ",re.sub(r"<[^>]+>"," ",sys.stdin.read()))))'
}

catalog_line() {   # catalog_line <release> -> first matching line (local additions are not used here)
    grep -E "^$1\|" "$CATALOG" || true
}

compare_versions() {   # compare_versions <release> <manager> <windows> <linux> <source>
    local branch="$1" mgr="$2" win="$3" linux="$4" source="$5"
    local line c_host c_gl c_gw
    line="$(catalog_line "$branch")"
    if [[ -z "$line" ]]; then
        warn "vGPU $branch (host driver $mgr) is listed by $source but missing from data/drivers.tsv"
        return
    fi
    IFS='|' read -r _ c_host _ _ _ c_gl c_gw _ <<<"$line"
    if [[ "$c_host" != "$mgr" ]]; then
        warn "vGPU $branch: $source lists host driver $mgr, data/drivers.tsv has $c_host"
    fi
    if [[ -n "$c_gl" && "$c_gl" != "$linux" ]]; then
        warn "vGPU $branch: $source lists Linux guest driver $linux, data/drivers.tsv has $c_gl"
    fi
    if [[ -n "$c_gw" && "$c_gw" != "$win" ]]; then
        warn "vGPU $branch: $source lists Windows guest driver $win, data/drivers.tsv has $c_gw"
    fi
}

mirror_check_major() {   # mirror_check_major <major>
    local major="$1" branch host mirror mlinux mwin
    while IFS='|' read -r branch host; do
        [[ -n "$branch" ]] || continue
        mirror="$(python3 -I "$ROOT/tools/mirror_versions.py" "$branch" "$host" 2>/dev/null || true)"
        if [[ -n "$mirror" ]]; then
            mlinux="${mirror%%|*}"
            mwin="${mirror#*|}"
            compare_versions "$branch" "$host" "$mwin" "$mlinux" "mirror metadata"
        else
            echo "check-upstream: no official table or mirror metadata available for vGPU $branch"
        fi
    done < <(awk -F'|' -v m="$major." '!/^#/ && index($1,m) == 1 { print $1"|"$2 }' "$CATALOG")
}

# 0. Every catalog entry must have both guest driver versions.
while IFS= read -r branch; do
    [[ -n "$branch" ]] || continue
    warn "vGPU $branch has an empty guest_linux or guest_windows column in data/drivers.tsv"
done < <(awk -F'|' '!/^#/ && NF && ($6 == "" || $7 == "") { print $1 }' "$CATALOG")

# 1. NVIDIA release notes, one page per major branch. Probe a few majors past the newest known one.
newest="$(grep -v '^#' "$CATALOG" | cut -d'|' -f1 | cut -d. -f1 | sort -n | tail -n1)"
for ((major = 16; major <= newest + 2; major++)); do
    base="https://docs.nvidia.com/vgpu/$major.0/grid-vgpu-release-notes-generic-linux-kvm"
    if curl -fsSL --max-time 30 -A "proxmox-vgpu-installer/check-upstream" "$base/release-notes.html" -o "$TMP/rn" 2>/dev/null \
        || curl -fsSL --max-time 30 -A "proxmox-vgpu-installer/check-upstream" "https://archive.docs.nvidia.com/vgpu/$major.0/grid-vgpu-release-notes-generic-linux-kvm/release-notes.html" -o "$TMP/rn" 2>/dev/null; then
        rows="$(python3 -I "$ROOT/tools/release_notes_table.py" "$TMP/rn" 2>/dev/null || true)"
        if [[ -n "$rows" ]]; then
            while IFS='|' read -r branch mgr win linux; do
                compare_versions "$branch" "$mgr" "$win" "$linux" "NVIDIA release notes"
            done <<<"$rows"
            continue
        fi
    fi
    # NVIDIA moved 16.x-18.x to an archive host that can reject automated clients (403).
    # The mirror's package names still let us verify host/guest versions for those branches.
    mirror_check_major "$major"
done

# 2. Proxmox-tested kernel series
if curl -fsSL --max-time 30 "https://pve.proxmox.com/wiki/NVIDIA_vGPU_on_Proxmox_VE" -o "$TMP/wiki" 2>/dev/null; then
    text_of <"$TMP/wiki" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9a-z]+)*-pve [0-9]+\.[0-9]+ [0-9]{3}\.[0-9]+\.[0-9]+' \
        | sort -u | while read -r kernel branch _; do
            series="$(cut -d. -f1-2 <<<"$kernel")"
            maxk="$(catalog_line "$branch" | cut -d'|' -f3)"
            [[ -z "$maxk" ]] && continue
            if [[ "$(printf '%s\n%s\n' "$maxk" "$series" | sort -V | tail -n1)" != "$maxk" ]]; then
                echo "::warning::vGPU $branch is Proxmox-tested on kernel $series but max_kernel is $maxk"
            fi
        done
fi

# 3. vgpu_unlock patches
if curl -fsSL --max-time 30 "https://gitlab.com/api/v4/projects/polloloco%2Fvgpu-proxmox/repository/tree?per_page=100" -o "$TMP/patches" 2>/dev/null; then
    python3 -I -c 'import json,sys; print("\n".join(x["name"][:-6] for x in json.load(open(sys.argv[1])) if x["name"].endswith(".patch")))' "$TMP/patches" \
        | while read -r p; do
            [[ "$p" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || continue   # never feed remote names to arithmetic
            (( 10#${p%%.*} >= 535 )) || continue
            grep -q "|$p|" "$CATALOG" || echo "::warning::Patch $p.patch exists upstream but host driver $p is not in data/drivers.tsv"
        done
fi

# 4. GPU device IDs present in the anomixer fork database but missing locally.
if curl -fsSL --max-time 30 -A "proxmox-vgpu-installer/check-upstream" \
    "https://raw.githubusercontent.com/anomixer/proxmox-vgpu-installer/main/gpu_info.db" -o "$TMP/gpu_info.db" 2>/dev/null; then
    while IFS= read -r missing_id; do
        [[ -n "$missing_id" ]] && warn "GPU 10de:$missing_id from anomixer gpu_info.db is missing in data/gpu_info.psv"
    done < <(python3 -I - "$TMP/gpu_info.db" "$ROOT/data/gpu_info.psv" <<'PY'
import sqlite3
import sys

db, psv = sys.argv[1], sys.argv[2]
local = set()
with open(psv, encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("#") or not line.strip():
            continue
        fields = line.rstrip("\n").split("|")
        if len(fields) == 6:
            local.add(fields[1].lower())
con = sqlite3.connect("file:" + db + "?mode=ro", uri=True)
for (device_id,) in con.execute("select deviceid from gpu_info"):
    if device_id.lower() not in local:
        print(device_id.lower())
PY
    )
fi

echo "check-upstream: done ($issues catalog differences from upstream)"
