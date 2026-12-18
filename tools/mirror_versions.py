#!/usr/bin/env python3
"""Resolve guest driver versions from an unofficial Alist vGPU package tree.

Usage: mirror_versions.py <release> <expected-host-version>
Output: linux|windows   (empty when the tree cannot be resolved confidently)

MIRROR_API_BASE and MIRROR_FIXTURE_DIR can be set for tests/overrides. In fixture mode
the file <MIRROR_FIXTURE_DIR>/<release>.json is read instead of using the network.
"""
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

DEFAULT_API = "https://alist.homelabproject.cc/api/fs/list"


def list_dir(path):
    fixture = os.environ.get("MIRROR_FIXTURE_DIR")
    if fixture:
        name = path.rsplit("/", 1)[-1] + ".json"
        with open(os.path.join(fixture, name), encoding="utf-8") as fh:
            data = json.load(fh)
        return ((data.get("data") or {}).get("content")) or []
    base = os.environ.get("MIRROR_API_BASE", DEFAULT_API)
    url = base + "?path=" + urllib.parse.quote(path, safe="/")
    req = urllib.request.Request(url, headers={"User-Agent": "proxmox-vgpu-installer"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = json.load(resp)
    if data.get("code") != 200 or data.get("data") is None:
        return []
    return data["data"].get("content") or []


def version_key(text):
    return tuple(int(x) for x in text.split("."))


def main():
    if len(sys.argv) != 3:
        print("usage: mirror_versions.py <release> <host-version>", file=sys.stderr)
        return 2
    release, host = sys.argv[1], sys.argv[2]
    root = "/foxipan/vGPU/" + release
    linux = ""
    windows = ""
    try:
        items = list_dir(root)
    except Exception:
        return 0
    # Prefer explicit Guest_Drivers files, which encode the role in the filename.
    for item in items:
        name = item.get("name", "")
        if item.get("is_dir") and any(k in name.lower() for k in ("guest", "grid", "nvidia")):
            try:
                children = list_dir(root + "/" + name)
            except Exception:
                children = []
            for child in children:
                cname = child.get("name", "")
                if child.get("is_dir") and any(k in cname.lower() for k in ("guest", "host")):
                    try:
                        grand = list_dir(root + "/" + name + "/" + cname)
                    except Exception:
                        grand = []
                    for entry in grand:
                        ename = entry.get("name", "")
                        m = re.match(r"NVIDIA-Linux-x86_64-([0-9.]+)-grid\.run$", ename)
                        if m:
                            linux = m.group(1)
                        m = re.match(r"([0-9.]+)_grid_win.*\.exe$", ename, re.I)
                        if m:
                            windows = m.group(1)
    # Fall back to NVIDIA-GRID-Linux-KVM-<host>[-<linux>]-<windows>[.zip] names.
    for item in items:
        name = item.get("name", "")
        base = re.sub(r"\.zip$", "", name)
        m = re.match(r"NVIDIA-GRID-Linux-KVM-([0-9.]+)(?:-([0-9.]+))?-([0-9.]+)$", base)
        if not m:
            continue
        first, middle, last = m.groups()
        if first != host:
            continue
        if middle:
            linux = linux or middle
        else:
            # Two-version packages use the host version for the Linux guest driver.
            linux = linux or first
        windows = windows or last
    if not linux or not windows:
        return 0
    # Keep only syntactically valid dotted versions.
    for value in (linux, windows):
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", value):
            return 0
    print(linux + "|" + windows)
    return 0


if __name__ == "__main__":
    sys.exit(main())
