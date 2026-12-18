#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034,SC2016,SC2030,SC2031  # test idioms: a && ok || fail, vars consumed by sourced libs, subshell isolation
# Test suite. Runs real installer code against mocked Proxmox commands.
# It modifies /etc, so run it in a throw-away container:   tests/docker-test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOCKBIN="$(mktemp -d)"
export MOCK_LOG="$MOCKBIN/calls.log"
RESULTS="$MOCKBIN/results"; : >"$RESULTS"

if [[ ! -f /.dockerenv && "${ALLOW_HOST_TESTS:-}" != 1 ]]; then
    echo "Refusing to run outside a container (it edits /etc). Use tests/docker-test.sh" >&2
    exit 1
fi

for cmd in pveversion uname lspci proxmox-boot-tool mokutil apt-get apt-cache dpkg dpkg-query \
    systemctl git update-grub update-initramfs nvidia-smi mdevctl reboot docker qm pvesm \
    timedatectl zpool findmnt modprobe; do
    ln -sf "$ROOT/tests/mocks/mock.sh" "$MOCKBIN/$cmd"
done
mkdir -p /root/.cargo/bin && ln -sf "$ROOT/tests/mocks/mock.sh" /root/.cargo/bin/cargo
export PATH="$MOCKBIN:$PATH" HOME=/root NO_COLOR=1

ok()   { echo ok >>"$RESULTS"; printf 'ok   %s\n' "$1"; }
fail() { echo fail >>"$RESULTS"; printf 'FAIL %s\n' "$1"; [[ -n "${2:-}" ]] && printf '     %s\n' "${2:0:2000}"; return 0; }
assert_eq()       { [[ "$2" == "$3" ]] && ok "$1" || fail "$1" "expected '$3', got '$2'"; }
assert_contains() { [[ "$2" == *"$3"* ]] && ok "$1" || fail "$1" "'$3' not found in: ${2:0:400}"; }
assert_not_contains() { [[ "$2" != *"$3"* ]] && ok "$1" || fail "$1" "unexpected '$3'"; }
assert_file_contains() { grep -qF -- "$3" "$2" 2>/dev/null && ok "$1" || fail "$1" "'$3' not in $2"; }

T1000='0000:01:00.0 VGA compatible controller [0300]: NVIDIA Corporation TU117GL [T1000 8GB] [10de:1ff0] (rev a1)\n'
P4='0000:03:00.0 3D controller [0302]: NVIDIA Corporation GP104GL [Tesla P4] [10de:1bb3] (rev a1)\n'
GTX1650='0000:04:00.0 VGA compatible controller [0300]: NVIDIA Corporation TU117 [GeForce GTX 1650] [10de:1f82] (rev a1)\n'
A4000='0000:05:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA104GL [RTX A4000] [10de:24b0] (rev a1)\n'

reset_env() {
    rm -rf /var/lib/proxmox-vgpu-installer /etc/apt/sources.list.d/* /etc/modules-load.d/vfio.conf \
        /etc/udev/rules.d/90-vfio-pci.rules /etc/systemd/system/nvidia-* /opt/vgpu_unlock-rs \
        /etc/vgpu_unlock /etc/kernel/cmdline /root/config.txt
    : >"$MOCK_LOG"
    printf 'GRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >/etc/default/grub
    printf 'vfio\nvfio_virqfd\n' >/etc/modules
    printf 'vendor_id\t: GenuineIntel\n' >/tmp/cpuinfo
    unset MOCK_ARCH MOCK_ROOTFS MOCK_ZPOOL_FEATURE MOCK_PVE MOCK_KERNEL MOCK_LSPCI MOCK_PBT_STATUS MOCK_SB MOCK_APT_PKGNAMES MOCK_UNITS MOCK_PATCHES MOCK_MISSING
    export LOG_FILE=/tmp/installer.log
}

# Source the libraries for unit tests
load_libs() {
    SCRIPT_DIR="$ROOT"
    # shellcheck source=/dev/null
    for f in common system gpu sriov driver unlock licensing extras; do source "$ROOT/lib/$f.sh"; done
}

installer() { bash "$ROOT/proxmox-installer.sh" "$@" 2>&1; }

# ------------------------------------------------------------------ unit tests
reset_env
(
    load_libs
    assert_eq "host version from filename" "$(host_version_from_filename /x/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run)" "580.126.08"
    assert_eq "host version from custom filename" "$(host_version_from_filename NVIDIA-Linux-x86_64-535.230.02-vgpu-kvm-custom.run)" "535.230.02"
    host_version_from_filename foo.run >/dev/null && fail "rejects bad filename" || ok "rejects bad filename"
    assert_eq "filename from url (query, %20)" "$(filename_from_url 'https://h/a%20b/NVIDIA-Linux-x86_64-1.2.3-vgpu-kvm.run?token=x#frag')" "NVIDIA-Linux-x86_64-1.2.3-vgpu-kvm.run"
    catalog_get 19.4 && assert_eq "catalog 19.4 host" "$C_HOST" "580.126.08"
    assert_eq "catalog max kernel 16.14" "$(catalog_get 16.14; echo "$C_MAXK")" "7.0"
    assert_eq "branch for host" "$(catalog_branch_for_host 550.54.10)" "17.0"
    assert_eq "unknown 580.x maps to 19" "$(branch_major_for_host 580.999.01)" "19"
    assert_eq "unknown future major maps to nothing" "$(branch_major_for_host 999.1.1)" ""
    assert_contains "major branch list" "$(catalog_major_branches)" "20;19;18;17;16"
    assert_contains "T1000 is vgpu_unlock capable (#12)" "$(gpu_lookup 1FF0)" "|Yes|"
    assert_contains "GTX 750 Ti is capable (#26)" "$(gpu_lookup 1380)" "|Yes|16|"
    assert_contains "Tesla P4 is native on 16.x (#5)" "$(gpu_lookup 1bb3)" "|Native|16;"
    assert_contains "Tesla P40 limited to 16.x (#25)" "$(gpu_lookup 1b38)" "|Native|16;"
    assert_contains "RTX A4000 not capable (#23)" "$(gpu_lookup 24b0)" "|No|"
    assert_eq "intersect branches" "$(intersect_branches '19;18;17;16' '16;15')" "16"
    version_ge 6.14 6.8 && ok "version_ge 6.14 >= 6.8" || fail "version_ge 6.14 >= 6.8"
    version_ge 6.5 6.8 && fail "version_ge 6.5 < 6.8" || ok "version_ge 6.5 < 6.8"
    assert_eq "kernel series" "$(kernel_series 6.8.12-9-pve)" "6.8"
    STATE_DIR=/tmp/st STATE_FILE=/tmp/st/state; rm -rf /tmp/st
    state_set STEP 2; state_set STEP 3; state_set VGPU_SUPPORT Yes
    assert_eq "state roundtrip/overwrite" "$(state_get STEP)" "3"
    assert_eq "state second key" "$(state_get VGPU_SUPPORT)" "Yes"
)

# Legacy config migration (#3)
reset_env
(
    load_libs
    printf 'STEP=2\nVGPU_SUPPORT=Yes\nDRIVER_VERSION=17,16\nURL=$(touch /tmp/pwned)\n' >/root/config.txt
    migrate_legacy_config >/dev/null
    assert_eq "legacy STEP imported" "$(state_get STEP)" "2"
    assert_eq "legacy branches imported" "$(state_get DRIVER_BRANCHES)" "17;16"
    [[ ! -e /tmp/pwned ]] && ok "legacy config is parsed, not executed" || fail "legacy config executed"
)

# Kernel modules (#7)
reset_env
(
    load_libs; RUNNING_KERNEL=6.8.12-9-pve
    configure_modules >/dev/null
    assert_not_contains "no vfio_virqfd on >=6.2" "$(cat /etc/modules-load.d/vfio.conf)" "vfio_virqfd"
    assert_file_contains "obsolete vfio_virqfd commented" /etc/modules "# vfio_virqfd"
    RUNNING_KERNEL=5.15.143-1-pve; configure_modules >/dev/null
    assert_file_contains "vfio_virqfd on old kernels" /etc/modules-load.d/vfio.conf "vfio_virqfd"
)

# GRUB kernel params are idempotent
reset_env
(
    load_libs; CPU_VENDOR=GenuineIntel
    configure_iommu >/dev/null; configure_iommu >/dev/null
    assert_eq "grub params added once" "$(grep -c 'intel_iommu=on' /etc/default/grub)" "1"
    assert_file_contains "grub line" /etc/default/grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on iommu=pt"'
    assert_contains "update-grub called" "$(cat "$MOCK_LOG")" "update-grub"
)

# systemd-boot (#11)
reset_env
(
    load_libs; CPU_VENDOR=AuthenticAMD
    mkdir -p /etc/kernel; echo "root=ZFS=rpool/ROOT/pve-1 boot=zfs" >/etc/kernel/cmdline
    export MOCK_PBT_STATUS="ABCD-1234 is configured with: uefi (versions: 6.14.11-4-pve), systemd-boot"
    configure_iommu >/dev/null; configure_iommu >/dev/null
    assert_eq "systemd-boot cmdline" "$(cat /etc/kernel/cmdline)" "root=ZFS=rpool/ROOT/pve-1 boot=zfs iommu=pt"
    assert_contains "proxmox-boot-tool refresh" "$(cat "$MOCK_LOG")" "proxmox-boot-tool refresh"
    assert_not_contains "grub untouched" "$(cat /etc/default/grub)" "iommu=pt"
)

# PVE 9 deb822 repositories (#31)
reset_env
(
    load_libs; PVE_MAJOR=9 DEBIAN_CODENAME=trixie ASSUME_YES=true
    mkdir -p /etc/apt/sources.list.d
    printf 'Types: deb\nURIs: https://enterprise.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-enterprise\n' >/etc/apt/sources.list.d/pve-enterprise.sources
    printf 'Types: deb\nURIs: https://enterprise.proxmox.com/debian/ceph-squid\nSuites: trixie\nComponents: enterprise\n' >/etc/apt/sources.list.d/ceph.sources
    configure_repositories >/dev/null
    assert_file_contains "enterprise disabled" /etc/apt/sources.list.d/pve-enterprise.sources "Enabled: no"
    assert_file_contains "no-subscription added" /etc/apt/sources.list.d/proxmox.sources "Components: pve-no-subscription"
    assert_file_contains "ceph no-subscription" /etc/apt/sources.list.d/ceph-no-subscription.sources "ceph-squid"
)

# PVE 8 one-line repositories
reset_env
(
    load_libs; PVE_MAJOR=8 DEBIAN_CODENAME=bookworm ASSUME_YES=true
    mkdir -p /etc/apt/sources.list.d
    echo "deb https://enterprise.proxmox.com/debian/pve bookworm pve-enterprise" >/etc/apt/sources.list.d/pve-enterprise.list
    configure_repositories >/dev/null; configure_repositories >/dev/null
    assert_file_contains "pve8 enterprise commented" /etc/apt/sources.list.d/pve-enterprise.list "# deb https://enterprise"
    assert_eq "pve8 no-subscription once" "$(cat /etc/apt/sources.list.d/*.list | grep -c '^deb http://download.proxmox.com/debian/pve bookworm pve-no-subscription')" "1"
)

# Kernel selection for old drivers (#6, #21, #28)
reset_env
(
    load_libs; PVE_MAJOR=9 RUNNING_KERNEL=6.17.2-1-pve ASSUME_YES=true
    export MOCK_APT_PKGNAMES='proxmox-kernel-6.17.2-1-pve-signed\nproxmox-kernel-6.14.8-2-pve\nproxmox-kernel-6.14.11-4-pve-signed\nproxmox-kernel-6.8.12-9-pve\n'
    assert_eq "best kernel <= 6.14" "$(candidate_kernels 6.14 | head -n1)" "6.14.11-4-pve"
    ensure_kernel_for_branch 6.14 >/dev/null; rc=$?
    assert_eq "pin requires reboot" "$rc" "2"
    assert_contains "kernel pinned" "$(cat "$MOCK_LOG")" "proxmox-boot-tool kernel pin 6.14.11-4-pve"
    : >"$MOCK_LOG"
    ensure_kernel_for_branch 7.0 >/dev/null; rc=$?
    assert_eq "new enough kernel needs no pin" "$rc" "0"
    assert_not_contains "no pin" "$(cat "$MOCK_LOG")" "kernel pin"
)

# Driver choice respects GPU generation (#25: Pascal must not get 17+)
reset_env
(
    load_libs; RUNNING_KERNEL=6.14.11-4-pve VGPU_SUPPORT=Native SUPPORTED_BRANCHES="16;15;14" ASSUME_YES=true
    out="$(choose_driver_branch 2>&1; echo "CHOSEN=$DRIVER_BRANCH")"
    assert_contains "pascal default is newest 16.x usable" "$out" "CHOSEN=16.14"
    assert_not_contains "no 17.x offered for pascal" "$out" "17.6"
    VGPU_SUPPORT=Yes SUPPORTED_BRANCHES="19;18;17;16" PATCH_DIR=/tmp/patches; mkdir -p /tmp/patches; : >/tmp/patches/570.172.07.patch
    out="$(choose_driver_branch 2>&1; echo "CHOSEN=$DRIVER_BRANCH")"
    assert_contains "unlock picks release with patch" "$out" "CHOSEN=18.4"
    assert_not_contains "unlock hides releases without patch" "$out" "19.4"
)

# ------------------------------------------------------------- integration
# Full step 1 for a single T1000 on PVE 9 (#12, #31)
reset_env
export MOCK_LSPCI="$T1000" MOCK_KERNEL=6.14.11-4-pve
out="$(installer --step 1 --yes)"; rc=$?
assert_eq "step1 exit code" "$rc" "0"
assert_contains "T1000 detected as unlock" "$out" "vGPU via vgpu_unlock"
assert_eq "state STEP=2" "$(sed -n 's/^STEP=//p' /var/lib/proxmox-vgpu-installer/state)" "2"
assert_file_contains "unlock drop-in" /etc/systemd/system/nvidia-vgpu-mgr.service.d/vgpu_unlock.conf "LD_PRELOAD=/opt/vgpu_unlock-rs/target/release/libvgpu_unlock_rs.so"
assert_file_contains "profile override template (#19)" /etc/vgpu_unlock/profile_override.toml "frl_enabled = 0"
assert_not_contains "no service enable in step 1 (#27)" "$(cat "$MOCK_LOG")" "systemctl enable"
assert_contains "initramfs updated" "$(cat "$MOCK_LOG")" "update-initramfs -u -k all"
assert_contains "reboot offered" "$out" "Rebooting"

# Step 2 continues automatically and installs the patched driver (#3, #5, #27)
mkdir -p /tmp/drv
cat >/tmp/drv/NVIDIA-Linux-x86_64-580.65.05-vgpu-kvm.run <<'EOF'
#!/bin/sh
case "$1" in
  --apply-patch) cp "$0" "${0%.run}-custom.run" ;;
  --advanced-options) echo "  --kernel-module-type=KERNEL-MODULE-TYPE" ;;
  *) echo "driver-install $(basename "$0") $*" >>"$MOCK_LOG" ;;
esac
EOF
chmod +x /tmp/drv/*.run
export MOCK_UNITS="nvidia-vgpu-mgr.service"
export IOMMU_CLASS_DIR=/tmp/iommu; mkdir -p /tmp/iommu/dmar0
out="$(installer --yes --file /tmp/drv/NVIDIA-Linux-x86_64-580.65.05-vgpu-kvm.run)"; rc=$?
assert_eq "step2 exit code" "$rc" "0"
assert_contains "auto continues with step 2" "$out" "continuing with step 2"
assert_contains "patched installer used" "$(cat "$MOCK_LOG")" "driver-install NVIDIA-Linux-x86_64-580.65.05-vgpu-kvm-custom.run --dkms -s -m=kernel"
assert_contains "vgpu-mgr enabled" "$(cat "$MOCK_LOG")" "systemctl enable --now nvidia-vgpu-mgr.service"
assert_not_contains "missing vgpud skipped" "$(cat "$MOCK_LOG")" "enable --now nvidia-vgpud.service"
assert_eq "state done" "$(sed -n 's/^STEP=//p' /var/lib/proxmox-vgpu-installer/state)" "done"
assert_contains "guest driver info" "$out" "580.65.06"

# Native card: no patching, no -m when installer lacks it
reset_env
export MOCK_LSPCI="$P4" MOCK_KERNEL=6.14.11-4-pve
installer --step 1 --yes >/dev/null
cat >/tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run <<'EOF'
#!/bin/sh
case "$1" in
  --apply-patch) echo "should not patch" >>"$MOCK_LOG" ;;
  --advanced-options) echo "  --no-kernel-module" ;;
  *) echo "driver-install $(basename "$0") $*" >>"$MOCK_LOG" ;;
esac
EOF
chmod +x /tmp/drv/*.run
out="$(installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run)"
assert_contains "native install" "$(cat "$MOCK_LOG")" "driver-install NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run --dkms -s"
assert_not_contains "native not patched" "$(cat "$MOCK_LOG")" "should not patch"
assert_not_contains "no -m for installers without it" "$(grep driver-install "$MOCK_LOG")" "-m=kernel"
[[ ! -e /opt/vgpu_unlock-rs ]] && ok "no vgpu_unlock for native P4 (#5)" || fail "no vgpu_unlock for native P4 (#5)"

# Wrong generation driver file is refused (#25 / #31 P4 on 18.x)
out="$(installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-580.65.05-vgpu-kvm.run)"; rc=$?
[[ $rc -ne 0 ]] && ok "P4 refuses 19.x driver" || fail "P4 refuses 19.x driver" "$out"

# Multiple GPUs: select two, pass through the rest (#15, #30, bug: wrong driver/ordering)
reset_env
export MOCK_LSPCI="$GTX1650$A4000$T1000"
out="$(installer --step 1 --yes --gpu 1,3)"; rc=$?
assert_eq "multi gpu step1" "$rc" "0"
assert_file_contains "A4000 passed through" /etc/udev/rules.d/90-vfio-pci.rules 'KERNELS=="0000:05:00.0"'
assert_not_contains "selected not passed through" "$(cat /etc/udev/rules.d/90-vfio-pci.rules)" '0000:01:00.0'
installer --step 1 --yes --gpu 1,3 >/dev/null
assert_eq "rules not duplicated" "$(grep -c '0000:05:00.0' /etc/udev/rules.d/90-vfio-pci.rules)" "1"
assert_eq "selected gpus stored" "$(sed -n 's/^SELECTED_GPUS=//p' /var/lib/proxmox-vgpu-installer/state)" "0000:04:00.0,0000:01:00.0"
out="$(installer --step 1 --yes --gpu 2)"; rc=$?
[[ $rc -ne 0 ]] && assert_contains "A4000 refused with hint" "$out" "--force-support" || fail "A4000 refused"
out="$(installer --step 1 --yes --gpu 9)"; rc=$?
[[ $rc -ne 0 ]] && assert_contains "invalid gpu number" "$out" "valid: 1-3" || fail "invalid gpu number"

# --force-support for unknown cards (#12, #23, #26)
reset_env
export MOCK_LSPCI='0000:01:00.0 VGA compatible controller [0300]: NVIDIA Corporation Future [10de:ffff]\n'
out="$(installer --step 1 --yes --force-support Native)"; rc=$?
assert_eq "forced unknown gpu" "$rc" "0"
assert_contains "force warning" "$out" "Forcing"

# Secure Boot: key generated and enrolment requested (#9)
if ! command -v openssl >/dev/null; then
    echo "skip Secure Boot tests (openssl missing)"
else
reset_env
export MOCK_LSPCI="$P4" MOCK_SB="SecureBoot enabled"
out="$(installer --step 1 --yes)"
assert_contains "mok import" "$(cat "$MOCK_LOG")" "mokutil --import /var/lib/dkms/mok.pub"
assert_contains "mok instructions" "$out" "Enroll MOK"
out="$(installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run)"; rc=$?
[[ $rc -ne 0 ]] && assert_contains "step2 blocks until enrolled" "$out" "not enrolled" || fail "step2 blocks until enrolled"
export MOCK_MOK_TEST="/var/lib/dkms/mok.pub is already enrolled"
: >"$MOCK_LOG"
installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run >/dev/null
assert_contains "signing args passed" "$(cat "$MOCK_LOG")" "--module-signing-secret-key=/var/lib/dkms/mok.key --module-signing-public-key=/var/lib/dkms/mok.pub"
unset MOCK_SB MOCK_MOK_TEST
fi

# --url derives the filename (bug: extract_filename_from_url did not exist)
reset_env
(
    load_libs; WORK_DIR=/tmp/w; DRY_RUN=true DRIVER_URL='https://example.invalid/dl/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run?sig=abc'
    out="$(obtain_driver 2>&1; echo "BR=$DRIVER_BRANCH")"
    assert_contains "url download name" "$out" "/tmp/w/NVIDIA-Linux-x86_64-580.126.08-vgpu-kvm.run"
    assert_contains "url branch detection" "$out" "BR=19.4"
)

# Dry run changes nothing
reset_env
export MOCK_LSPCI="$T1000"
before="$(md5sum /etc/default/grub)"
out="$(installer --step 1 --yes --dry-run)"
assert_eq "dry-run leaves grub alone" "$(md5sum /etc/default/grub)" "$before"
[[ ! -e /var/lib/proxmox-vgpu-installer/state ]] && ok "dry-run writes no state" || fail "dry-run writes no state"
assert_contains "dry-run shows commands" "$out" "[dry-run]"

# Informational commands
assert_contains "--list-drivers" "$(installer --list-drivers)" "16.14"
assert_contains "--lookup-gpu" "$(installer --lookup-gpu 1eb8)" "Tesla T4"
assert_contains "--help" "$(installer --help)" "--force-support"

# Licensing: SNAT fix and remove (#13, #20)
reset_env
(
    load_libs; ASSUME_YES=true DEBIAN_CODENAME=trixie
    mkdir -p /etc/pve/sdn && echo x >/etc/pve/sdn/zones.cfg
    mkdir -p /etc/docker; echo '{"log-level":"warn"}' >/etc/docker/daemon.json
    configure_docker_networking >/dev/null 2>&1
    assert_file_contains "iptables disabled" /etc/docker/daemon.json '"iptables": false'
    assert_file_contains "existing daemon.json kept" /etc/docker/daemon.json '"log-level": "warn"'
    DLS_COMPOSE=/tmp/dls.yml; : >"$DLS_COMPOSE"
    remove_licensing >/dev/null 2>&1
    assert_contains "compose down on remove" "$(cat "$MOCK_LOG")" "docker compose -f /tmp/dls.yml down -v"
)

# Licensing install writes working token scripts
command -v openssl >/dev/null && command -v python3 >/dev/null || echo "skip licensing install test (openssl/python3 missing)"
command -v openssl >/dev/null && command -v python3 >/dev/null && reset_env && (
    load_libs; ASSUME_YES=true DEBIAN_CODENAME=trixie DRIVER_BRANCH=17.0 LICENSE_OUT_DIR=/tmp/lic DLS_DIR=/tmp/dls DLS_COMPOSE=/tmp/dls/docker-compose.yml
    export DLS_PORT=8443
    install_licensing >/dev/null 2>&1
    assert_file_contains "compose file port" /tmp/dls/docker-compose.yml '"8443:443"'
    assert_file_contains "linux script verifies cert" /tmp/lic/license_linux.sh 'curl --cacert fastapi-dls.crt -fL "https://'
    assert_file_contains "linux script token path" /tmp/lic/license_linux.sh 'client_configuration_token_$(date'
    bash -n /tmp/lic/license_linux.sh && ok "linux script syntax" || fail "linux script syntax"
    assert_file_contains "windows script cert" /tmp/lic/license_windows.ps1 '$cert = Join-Path $PSScriptRoot "fastapi-dls.crt"'
    [[ -s /tmp/lic/fastapi-dls.crt ]] && ok "certificate exported" || fail "certificate exported"
    openssl x509 -in /tmp/lic/fastapi-dls.crt -noout -ext subjectAltName 2>/dev/null | grep -q 'IP Address\|DNS' && ok "certificate has SAN" || fail "certificate has SAN"
    assert_contains "compose up" "$(cat "$MOCK_LOG")" "docker compose -f /tmp/dls/docker-compose.yml up -d"
)

# ------------------------------------------------------------- v2.1: merged from fork review
A16='0000:41:00.0 3D controller [0302]: NVIDIA Corporation GA107GL [A2 / A16] [10de:25b6] (rev a1)\n'
A16VF='0000:41:00.4 3D controller [0302]: NVIDIA Corporation GA107GL [A2 / A16] [10de:25b6] (rev a1)\n'

# Data matches the NVIDIA support matrix and newest releases
reset_env
(
    load_libs
    catalog_get 21.1 && ok "catalog has vGPU 21.1" || fail "catalog has vGPU 21.1"
    assert_eq "21.1 host driver" "$C_HOST" "620.70.04"
    catalog_get 19.8; assert_eq "19.8 PVE-tested up to 7.3" "$C_MAXK" "7.3"
    catalog_get 16.5; [[ -n "$C_URL" ]] && ok "16.5 shares 16.4 download" || fail "16.5 shares 16.4 download"
    assert_contains "T4 supports 21" "$(gpu_lookup 1eb8)" "|Native|21;20;19"
    assert_contains "V100 supports up to 19" "$(gpu_lookup 1db4)" "|Native|19;18;17"
    assert_contains "M10 supports up to 19" "$(gpu_lookup 13bd)" "|Native|19;"
    assert_contains "Tesla M4 not capable" "$(gpu_lookup 1431)" "|No|"
    chip_needs_sriov GA107 && ok "Ampere needs SR-IOV" || fail "Ampere needs SR-IOV"
    chip_needs_sriov GB202 && ok "Blackwell needs SR-IOV" || fail "Blackwell needs SR-IOV"
    ! chip_needs_sriov TU104 && ok "Turing has no SR-IOV" || fail "Turing has no SR-IOV"
)

# ARM64 hosts are refused with an explanation
reset_env
out="$(MOCK_ARCH=aarch64 installer --step 1 --yes)"; rc=$?
[[ $rc -ne 0 ]] && ok "arm64 refused" || fail "arm64 refused" "$out"
assert_contains "arm64 explanation" "$out" "only available on x86_64"

# OpenZFS 2.4 root pool: never pin a 6.x kernel (would not boot)
reset_env
(
    load_libs; export MOCK_ROOTFS=zfs MOCK_ZPOOL_FEATURE=active
    zfs_blocks_kernel 6.14 && ok "zfs 2.4 blocks 6.14" || fail "zfs 2.4 blocks 6.14"
    ! zfs_blocks_kernel 7.0 && ok "zfs 2.4 allows 7.0" || fail "zfs 2.4 allows 7.0"
    RUNNING_KERNEL=7.0.14-30-pve VGPU_SUPPORT=Native SUPPORTED_BRANCHES="19;18;17" ASSUME_YES=true
    out="$(choose_driver_branch 2>&1; echo "CHOSEN=$DRIVER_BRANCH")"
    assert_contains "zfs: compatible release chosen" "$out" "CHOSEN=19.8"
    assert_not_contains "zfs: 18.x needing 6.14 hidden" "$out" "18.4 "
    out="$( (ensure_kernel_for_branch 6.14) 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && ok "zfs: pin refused" || fail "zfs: pin refused" "$out"
    assert_contains "zfs: explanation" "$out" "OpenZFS 2.4"
    export MOCK_ZPOOL_FEATURE=disabled
    ! zfs_blocks_kernel 6.14 && ok "zfs without 2.4 features may pin" || fail "zfs without 2.4 features may pin"
)

# SR-IOV virtual functions are not listed as separate GPUs
reset_env
(
    load_libs; export PCI_SYSFS=/tmp/pcisys MOCK_LSPCI="$A16$A16VF"
    mkdir -p /tmp/pcisys/0000:41:00.4 && : >/tmp/pcisys/0000:41:00.4/physfn
    detect_gpus
    assert_eq "VF skipped in detection" "${#GPU_ADDR[@]}" "1"
)

# Ampere native: Proxmox helper installed, SR-IOV enabled with pve-nvidia-sriov@ALL
reset_env
export MOCK_LSPCI="$A16" MOCK_KERNEL=7.0.14-30-pve MOCK_MISSING="pve-nvidia-vgpu-helper"
out="$(installer --step 1 --yes)"; rc=$?
assert_eq "A16 step1 exit code" "$rc" "0"
assert_contains "SR-IOV announced" "$out" "SR-IOV"
assert_contains "vgpu helper installed" "$(cat "$MOCK_LOG")" "pve-nvidia-vgpu-helper"
assert_file_contains "nova blacklisted" /etc/modprobe.d/blacklist-nouveau.conf "blacklist nova_core"
cat >/tmp/drv/NVIDIA-Linux-x86_64-620.70.04-vgpu-kvm.run <<'EOF'
#!/bin/sh
case "$1" in
  --advanced-options) echo "  --kernel-module-type=KERNEL-MODULE-TYPE" ;;
  *) echo "driver-install $(basename "$0") $*" >>"$MOCK_LOG" ;;
esac
EOF
chmod +x /tmp/drv/*.run
export MOCK_UNITS="nvidia-vgpu-mgr.service pve-nvidia-sriov@.service"
out="$(installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-620.70.04-vgpu-kvm.run)"; rc=$?
assert_eq "A16 step2 exit code" "$rc" "0"
assert_contains "21.1 recognised" "$out" "21.1"
assert_contains "pve sriov service enabled" "$(cat "$MOCK_LOG")" "systemctl enable --now pve-nvidia-sriov@ALL.service"
assert_contains "VF usage hint" "$out" "virtual function"

# Without the Proxmox helper a built-in SR-IOV unit is written
: >"$MOCK_LOG"; rm -f /etc/systemd/system/nvidia-vgpu-sriov.service
export MOCK_UNITS="nvidia-vgpu-mgr.service"
installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-620.70.04-vgpu-kvm.run >/dev/null
assert_file_contains "fallback sriov unit" /etc/systemd/system/nvidia-vgpu-sriov.service "ExecStart=/usr/lib/nvidia/sriov-manage -e ALL"
assert_contains "fallback unit enabled" "$(cat "$MOCK_LOG")" "systemctl enable --now nvidia-vgpu-sriov.service"
unset MOCK_MISSING MOCK_UNITS

PASS="$(grep -c '^ok' "$RESULTS")" FAIL="$(grep -c '^fail' "$RESULTS")"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
