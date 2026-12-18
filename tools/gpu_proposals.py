"""Generate review-only additions from NVIDIA's vGPU matrix and KVM tables."""
import re
from collections import defaultdict

from release_notes_table import TableParser

KVM = "https://docs.nvidia.com/vgpu/latest/grid-vgpu-release-notes-generic-linux-kvm/validated-platforms.html"
PCI = "https://raw.githubusercontent.com/pciutils/pciids/master/pci.ids"


def kvm_models(html):
    parser = TableParser()
    parser.feed(html)
    models = {re.sub(r"\[\d+\]$", "", row[0]) for table in parser.tables
              if table and table[0][0] == "GPU" and "KVM" in " ".join(table[0])
              for row in table[1:] if row[0]}
    if not models:
        raise ValueError("Missing NVIDIA Linux/KVM GPU tables")
    return models


def nvidia_chips(text):
    chips = {}
    in_vendor = False
    for line in text.splitlines():
        if re.match(r"^[0-9a-f]{4}  ", line):
            in_vendor = line.startswith("10de  ")
        if in_vendor:
            match = re.match(r"^\t([0-9a-f]{4})  ([A-Z]{2}\d{3}[A-Z0-9]*) \[", line)
            if match:
                chips[match[1]] = match[2]
    if not chips:
        raise ValueError("Missing NVIDIA chips in pci.ids")
    return chips


def additions(local, drivers, products, limits, kvm, chips):
    ids = defaultdict(set)
    for device, names in products.items():
        for name in names:
            ids[name].add(device)
    versions = defaultdict(list)
    for release in drivers:
        major, minor = map(int, release.split("."))
        versions[major].append((major, minor))

    for name in sorted(kvm & limits.keys()):
        if len(ids[name]) != 1:
            continue
        device = next(iter(ids[name]))
        if device in local or len(products[device]) != 1 or device not in chips:
            continue
        first, last = limits[name]
        # The installer selects whole branches. Never include a partial first branch.
        branches = [str(major) for major in sorted(versions, reverse=True)
                    if min(versions[major]) >= first and (last is None or major <= last)]
        if branches:
            yield f"10de|{device}|{name}|Native|{';'.join(branches)}|{chips[device]}"


def propose(data, local, drivers, products, limits, kvm, chips):
    baseline = data / "nvidia-vgpu-models.txt"
    known = set(baseline.read_text(encoding="utf-8").splitlines())
    new = sorted(limits.keys() - known)
    for name in limits:
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 .()+/,-]*", name):
            raise ValueError("Unexpected characters in NVIDIA model name")
    rows = list(additions(local, drivers, products, limits, kvm, chips))
    if not new and not rows:
        return
    if new:
        baseline.write_text("".join(n + "\n" for n in sorted(known | set(new))), encoding="utf-8")
    if rows:
        with (data / "gpu_info.psv").open("a", encoding="utf-8") as file:
            file.writelines(row + "\n" for row in rows)
    lines = ["## NVIDIA vGPU catalog review", "",
             "New matrix entries are recorded for review even when no PCI mapping is safe.",
             "Only unambiguous Linux/KVM matches are proposed as native. No hardware was tested.", ""]
    for name in new:
        first, last = limits[name]
        lines.append(f"- {name} (first release {first[0]}.{first[1]}, last branch {last or 'TBD'})")
    if rows:
        lines += ["", "### Proposed catalog rows", "", "```text", *rows, "```"]
    lines += ["", "Verify subsystem IDs, chip, driver bounds and Proxmox behavior before merging.",
              "The bot regenerates this branch from main. Keep manual edits on a separate branch.", "",
              f"[KVM platforms]({KVM}) · [PCI chip labels]({PCI})"]
    return "\n".join(lines)
