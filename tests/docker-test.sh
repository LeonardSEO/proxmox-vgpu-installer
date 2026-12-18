#!/usr/bin/env bash
# Run shellcheck and the test suite in disposable containers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "== shellcheck"
docker run --rm -v "$ROOT:/mnt:ro" -w /mnt koalaman/shellcheck:stable -x -S style \
    proxmox-installer.sh lib/*.sh tests/*.sh tests/mocks/*.sh tools/*.sh tools/browser-lxc/*.sh
python3 -m py_compile tools/*.py tools/browser-lxc/*.py

for image in debian:trixie debian:bookworm debian:bullseye; do
    echo "== tests on $image"
    docker run --rm -v "$ROOT:/src:ro" "$image" bash -c \
        'apt-get update -qq >/dev/null; apt-get install -y -qq python3 openssl unzip git >/dev/null 2>&1; cp -r /src /work && bash /work/tests/run-tests.sh'
done
