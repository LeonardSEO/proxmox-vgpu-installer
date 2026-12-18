#!/usr/bin/env python3
"""Resolve an asset on the unofficial Alist vGPU mirror.

Usage:
  mirror_resolve.py host    <release> <expected-host-version>
  mirror_resolve.py guest   <release> <expected-host-version> <linux|windows> <expected-version>

Output (host):  url|run|filename   or   url|zip|filename
Output (guest): url|filename

MIRROR_API_BASE, MIRROR_DL_BASE and MIRROR_FIXTURE (path to a JSON map of path -> entries)
can be set for overrides and offline tests.
"""
import json
import os
import re
import sys
import urllib.parse
import urllib.request

DEFAULT_API = "https://alist.homelabproject.cc/api/fs/list"
DEFAULT_DL = "https://alist.homelabproject.cc/p/foxipan/vGPU"
ROOT = "/foxipan/vGPU"


def fixture_db():
    path = os.environ.get("MIRROR_FIXTURE")
    if not path:
        return None
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def list_dir(path):
    db = fixture_db()
    if db is not None:
        return db.get(path, [])
    api = os.environ.get("MIRROR_API_BASE", DEFAULT_API)
    url = api + "?path=" + urllib.parse.quote(path, safe="/")
    req = urllib.request.Request(url, headers={"User-Agent": "proxmox-vgpu-installer"})
    with urllib.request.urlopen(req, timeout=25) as resp:
        data = json.load(resp)
    if data.get("code") != 200 or data.get("data") is None:
        return []
    return data["data"].get("content") or []


def is_dir(item):
    return bool(item.get("is_dir") or item.get("type") == 1)


def make_url(release, rel):
    base = os.environ.get("MIRROR_DL_BASE", DEFAULT_DL).rstrip("/")
    return base + "/" + release + "/" + urllib.parse.quote(rel, safe="/")


def find_host(release, host):
    root = ROOT + "/" + release
    items = list_dir(root)
    if not items:
        return ""
    run_name = "NVIDIA-Linux-x86_64-" + host + "-vgpu-kvm.run"
    zip_re = re.compile(r"^NVIDIA-GRID-Linux-KVM-" + re.escape(host) + r"(?:-[0-9.]+)*\.zip$")

    # 1. Original .run in the release root or Host_Drivers.
    for item in items:
        name = item.get("name", "")
        if not is_dir(item) and name == run_name:
            return make_url(release, name) + "|run|" + name
    for item in items:
        name = item.get("name", "")
        if not is_dir(item) and zip_re.match(name):
            # Keep looking for a plain .run first; a zip is the second choice.
            continue
    for item in items:
        name = item.get("name", "")
        if not is_dir(item) or not any(k in name.lower() for k in ("host", "grid", "nvidia")):
            continue
        rel_dir = name
        if name.lower() == "host_drivers":
            candidates = [rel_dir]
        else:
            try:
                children = list_dir(root + "/" + name)
            except Exception:
                children = []
            candidates = []
            for child in children:
                cname = child.get("name", "")
                if not is_dir(child) and cname == run_name:
                    return make_url(release, rel_dir + "/" + cname) + "|run|" + cname
                if is_dir(child) and cname.lower() == "host_drivers":
                    candidates.append(rel_dir + "/" + cname)
        for candidate in candidates:
            try:
                files = list_dir(root + "/" + candidate)
            except Exception:
                continue
            for entry in files:
                ename = entry.get("name", "")
                if not is_dir(entry) and ename == run_name:
                    return make_url(release, candidate + "/" + ename) + "|run|" + ename
    # 2. Full NVIDIA Linux KVM package zip in the release root.
    for item in items:
        name = item.get("name", "")
        if not is_dir(item) and zip_re.match(name):
            return make_url(release, name) + "|zip|" + name
    return ""


def find_guest(release, host, kind, expected):
    root = ROOT + "/" + release
    try:
        items = list_dir(root)
    except Exception:
        return ""
    if not items:
        return ""
    linux_re = re.compile(r"^NVIDIA-Linux-x86_64-([0-9.]+)-grid\.run$")
    win_re = re.compile(r"^([0-9.]+)_grid_win.*\.exe$", re.I)

    def match(name):
        if kind == "linux":
            m = linux_re.match(name)
            return m and m.group(1) == expected
        if kind == "windows":
            m = win_re.match(name)
            return m and m.group(1) == expected
        return None

    # Breadth-first search, bounded to three directory levels below the release folder.
    queue = [(root, "", 0)]
    while queue:
        path, rel, depth = queue.pop(0)
        try:
            entries = list_dir(path)
        except Exception:
            continue
        for entry in entries:
            name = entry.get("name", "")
            if not is_dir(entry):
                if match(name):
                    full_rel = rel + "/" + name if rel else name
                    return make_url(release, full_rel) + "|" + name
            elif depth < 2 and any(k in name.lower() for k in ("guest", "grid", "driver", "nvidia")):
                queue.append((path + "/" + name, rel + "/" + name if rel else name, depth + 1))
    return ""


def main():
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    mode = sys.argv[1]
    if mode == "host" and len(sys.argv) == 4:
        print(find_host(sys.argv[2], sys.argv[3]))
        return 0
    if mode == "guest" and len(sys.argv) == 6:
        print(find_guest(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
