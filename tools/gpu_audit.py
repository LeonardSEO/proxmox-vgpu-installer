"""Report NVIDIA PCI ID and vGPU release discrepancies and optionally prepare a draft."""
import argparse
import re
from collections import defaultdict
from html import escape
from pathlib import Path
from urllib.request import urlopen

from release_notes_table import TableParser
from gpu_proposals import KVM, PCI, kvm_models, nvidia_chips, propose

DATA = Path(__file__).resolve().parents[1] / "data"
DEVICES = "https://raw.githubusercontent.com/NVIDIA/open-gpu-kernel-modules/main/README.md"
MATRIX = "https://docs.nvidia.com/vgpu/gpus-supported-by-vgpu.html"


def fetch(url):
    with urlopen(url, timeout=30) as response:
        return response.read().decode("utf-8")


def devices(markdown):
    products = defaultdict(set)
    table = False
    for line in markdown.splitlines():
        if re.fullmatch(r"\|\s*Product Name\s*\|\s*PCI ID\s*\|", line):
            table = True
            continue
        if not table:
            continue
        if not line.startswith("|"):
            break
        if re.fullmatch(r"[| :\-]+", line):
            continue
        _, name, ids, _ = line.split("|")
        if not re.fullmatch(r"[a-fA-F0-9]{4}(?:\s+[a-fA-F0-9]{4}){0,2}", ids.strip()):
            raise ValueError(f"Unexpected NVIDIA PCI ID: {ids}")
        products[ids.split()[0].lower()].add(name.strip())
    if not products:
        raise ValueError("Missing NVIDIA PCI device table")
    return products


def matrix(html):
    parser = TableParser()
    parser.feed(html)
    limits = {}
    for table in parser.tables:
        if not table or table[0][:1] != ["GPU Name"]:
            continue
        if not (table[0][1].startswith("First Supported") and table[0][2].startswith("Last Supported")):
            raise ValueError("Unexpected vGPU matrix header")
        for name, first, last, *_ in table[1:]:
            limits[name] = (version(first), None if last == "TBD" else int(last))
    if not limits:
        raise ValueError("Missing NVIDIA vGPU support matrix")
    return limits


def version(value):
    major, minor = value.split(".")
    return int(major), int(minor)


def key(name):
    return re.sub(r"[^a-z0-9]", "", name.lower().removeprefix("nvidia ").removesuffix(" generation"))


def audit(local, drivers, products, limits):
    missing, conflicts, unmatched, releases = [], [], [], []
    for device, names in sorted(products.items()):
        names_text = ", ".join(sorted(names))
        if device not in local:
            missing.append((device, names_text))
        elif key(local[device][0]) not in {key(name) for name in names}:
            conflicts.append((device, local[device][0], names_text))

    native = defaultdict(list)
    for device, (name, status, branches) in local.items():
        if status == "Native":
            native[key(name)].append((device, branches))
    for name, (first, last) in limits.items():
        if key(name) not in native:
            unmatched.append((name, f"{first[0]}.{first[1]}", last or "TBD"))
        for device, branches in native[key(name)]:
            outside = []
            for release in drivers:
                number = version(release)
                if str(number[0]) in branches and (number < first or (last and number[0] > last)):
                    outside.append(release)
            if outside:
                releases.append((device, name, ", ".join(outside)))
    return [
        ("Releases outside NVIDIA bounds", ("PCI ID", "Model", "Review releases"), releases),
        ("No exact native model match", ("NVIDIA model", "First release", "Last branch"), unmatched),
        ("PCI name differences", ("PCI ID", "Catalog", "NVIDIA"), conflicts),
        ("Linux PCI IDs absent from catalog", ("PCI ID", "NVIDIA products"), missing),
    ]


def catalog(name):
    for line in (DATA / name).read_text(encoding="utf-8").splitlines():
        if line.strip() and not line.startswith("#"):
            yield line.split("|")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--propose", type=Path, metavar="BODY", help="Update local catalogs and write a PR body when changes exist")
    args = parser.parse_args()
    products = devices(fetch(DEVICES))
    limits = matrix(fetch(MATRIX))
    local = {device: (name, status, branches.split(";"))
             for _, device, name, status, branches, _ in catalog("gpu_info.psv")}
    drivers = [row[0] for row in catalog("drivers.tsv")]
    report = audit(local, drivers, products, limits)
    print("# NVIDIA GPU catalog review")
    print(f"\n{len(local)} local IDs · [{len(products)} NVIDIA Linux IDs]({DEVICES}) · "
          f"[{len(limits)} vGPU models]({MATRIX})")
    print("\nLinux recognition alone does not establish vGPU support. Check aliases, subsystem IDs "
          "and KVM support before editing the catalog. Only published release bounds are checked.")
    for title, headers, rows in report:
        print(f"\n## {title} ({len(rows)})\n")
        if rows:
            print(" | ".join(headers))
            print(" | ".join("---" for _ in headers))
            for row in rows:
                print(" | ".join("<code>" + escape(str(cell)).replace("|", "&#124;") + "</code>" for cell in row))

    if args.propose:
        body = propose(DATA, local, drivers, products, limits,
                       kvm_models(fetch(KVM)), nvidia_chips(fetch(PCI)))
        if body:
            sources = f" · [NVIDIA devices]({DEVICES}) · [vGPU matrix]({MATRIX})\n"
            args.propose.write_text(body + sources, encoding="utf-8")


if __name__ == "__main__":
    main()
