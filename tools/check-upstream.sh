#!/usr/bin/env bash
# Compare data/drivers.tsv with upstream sources and print what is missing or outdated.
# Used by the weekly CI job; also handy before a release. Needs curl and python3.
#   - NVIDIA "Linux with KVM" release notes: every vGPU release and its host driver version
#   - Proxmox wiki: kernel series each release was tested with
#   - polloloco/vgpu-proxmox: vgpu_unlock patches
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

# 1. NVIDIA release notes, one page per major branch. Probe a few majors past the newest known one.
newest="$(grep -v '^#' "$CATALOG" | cut -d'|' -f1 | cut -d. -f1 | sort -n | tail -n1)"
for ((major = 16; major <= newest + 2; major++)); do
    base="https://docs.nvidia.com/vgpu/$major.0/grid-vgpu-release-notes-generic-linux-kvm"
    curl -fsSL "$base/release-notes.html" -o "$TMP/rn" 2>/dev/null \
        || curl -fsSL "$base/index.html" -o "$TMP/rn" 2>/dev/null || continue
    text_of <"$TMP/rn" | grep -oE "(^|[^0-9.])$major\.[0-9]+ [0-9]{3}\.[0-9]+\.[0-9]+" \
        | sed -E 's/^[^0-9]//' | sort -u >"$TMP/rel"
    while read -r branch host; do
        line="$(grep -E "^${branch//./\\.}\|" "$CATALOG" || true)"
        if [[ -z "$line" ]]; then
            warn "vGPU $branch (host driver $host) is released but missing from data/drivers.tsv"
        elif [[ "$(cut -d'|' -f2 <<<"$line")" != "$host" ]]; then
            warn "vGPU $branch: NVIDIA lists host driver $host, data/drivers.tsv has $(cut -d'|' -f2 <<<"$line")"
        fi
    done <"$TMP/rel"
done

# 2. Proxmox-tested kernel series
if curl -fsSL "https://pve.proxmox.com/wiki/NVIDIA_vGPU_on_Proxmox_VE" -o "$TMP/wiki" 2>/dev/null; then
    text_of <"$TMP/wiki" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9a-z]+)*-pve [0-9]+\.[0-9]+ [0-9]{3}\.[0-9]+\.[0-9]+' \
        | sort -u | while read -r kernel branch _; do
            series="$(cut -d. -f1-2 <<<"$kernel")"
            maxk="$(grep -E "^${branch//./\\.}\|" "$CATALOG" | cut -d'|' -f3)"
            [[ -z "$maxk" ]] && continue
            if [[ "$(printf '%s\n%s\n' "$maxk" "$series" | sort -V | tail -n1)" != "$maxk" ]]; then
                echo "::warning::vGPU $branch is Proxmox-tested on kernel $series but max_kernel is $maxk"
            fi
        done
fi

# 3. vgpu_unlock patches
if curl -fsSL "https://gitlab.com/api/v4/projects/polloloco%2Fvgpu-proxmox/repository/tree?per_page=100" -o "$TMP/patches" 2>/dev/null; then
    python3 -I -c 'import json,sys; print("\n".join(x["name"][:-6] for x in json.load(open(sys.argv[1])) if x["name"].endswith(".patch")))' "$TMP/patches" \
        | while read -r p; do
            [[ "${p%%.*}" -ge 535 ]] || continue
            grep -q "|$p|" "$CATALOG" || echo "::warning::Patch $p.patch exists upstream but host driver $p is not in data/drivers.tsv"
        done
fi

echo "check-upstream: done ($issues catalog differences from NVIDIA release notes)"
