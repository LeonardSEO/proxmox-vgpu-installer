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
    timedatectl zpool findmnt modprobe udevadm curl pct pveam; do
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
        /etc/vgpu_unlock /etc/kernel/cmdline /root/config.txt /tmp/mock-pct
    : >"$MOCK_LOG"
    printf 'GRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' >/etc/default/grub
    printf 'vfio\nvfio_virqfd\n' >/etc/modules
    printf 'vendor_id\t: GenuineIntel\n' >/tmp/cpuinfo
    unset MOCK_ARCH MOCK_ROOTFS MOCK_ZPOOL_FEATURE MOCK_PVE MOCK_KERNEL MOCK_LSPCI MOCK_PBT_STATUS MOCK_SB MOCK_APT_PKGNAMES MOCK_UNITS MOCK_PATCHES MOCK_MISSING
    unset MOCK_PBT_KERNEL_LIST MOCK_APT_AUTOREMOVE MOCK_CURL_MODE MOCK_CURL_FIXTURE MOCK_CURL_CONTENT MOCK_HEALTH_RC MOCK_PCT_DIR MOCK_PCT_PULL_SOURCE
    export LOG_FILE=/tmp/installer.log
    export STATE_DIR=/var/lib/proxmox-vgpu-installer STATE_FILE=/var/lib/proxmox-vgpu-installer/state
}

# Source the libraries for unit tests
load_libs() {
    SCRIPT_DIR="$ROOT"
    # shellcheck source=/dev/null
    for f in common system gpu sriov driver unlock licensing extras mirror lxc-browser merged; do source "$ROOT/lib/$f.sh"; done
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
    while IFS='|' read -r release host _; do
        catalog_get "$release"
        assert_eq "exact catalog lookup $release" "$C_BRANCH/$C_HOST" "$release/$host"
    done < <(catalog_lines)
    assert_eq "5070 Ti Laptop is not a native RTX PRO 5000" "$(gpu_lookup 2f18)" \
        "10de|2f18|NVIDIA GeForce RTX 5070 Ti Laptop GPU|No||GB205M"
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

# Retrying step 2 after success must invalidate done if verification fails.
(
    load_libs
    file=/tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run
    for failure in nvml missing-manager inactive-manager other-profiles; do
        unset MOCK_SMI_ERROR MOCK_MANAGER_INACTIVE MOCK_UNITS MOCK_TYPES
        case "$failure" in
            nvml) export MOCK_SMI_ERROR="Failed to initialize NVML: Driver/library version mismatch" ;;
            missing-manager) export MOCK_UNITS=nvidia-vgpud.service ;;
            inactive-manager) export MOCK_MANAGER_INACTIVE=true ;;
            other-profiles) export MOCK_TYPES="  other-123" ;;
        esac
        state_set STEP "done"
        out="$(installer --step 2 --yes --file "$file")"; rc=$?
        [[ $rc -ne 0 ]] && ok "$failure fails step 2" || fail "$failure fails step 2"
        assert_eq "$failure leaves step 2 pending" "$(state_get STEP)" "2"
        assert_not_contains "$failure no false success" "$out" "Installation finished"
    done
    assert_not_contains "no NVIDIA driver success without profiles" "$out" "NVIDIA driver loaded"
)

# A file from an earlier install must not override a new catalog selection.
(
    load_libs
    old=/tmp/drv/NVIDIA-Linux-x86_64-535.309.01-vgpu-kvm.run
    installer --step 1 --yes --file "$old" >/dev/null
    assert_eq "explicit file saved" "$(state_get DRIVER_FILE)" "$old"
    installer --step 1 --yes --driver 16.13 >/dev/null
    assert_eq "catalog selection clears previous driver file" "$(state_get DRIVER_FILE)" ""
    state_set DRIVER_FILE "$old"
    out="$(installer --step 2 --yes --dry-run)"
    assert_not_contains "resume ignores stale driver path" "$out" "Using driver file $old"
    assert_contains "resume uses selected release" "$out" "535.288.01"
)

# Wrong generation driver file is refused (#25 / #31 P4 on 18.x)
out="$(installer --step 2 --yes --file /tmp/drv/NVIDIA-Linux-x86_64-580.65.05-vgpu-kvm.run)"; rc=$?
[[ $rc -ne 0 ]] && ok "P4 refuses 19.x driver" || fail "P4 refuses 19.x driver" "$out"

# fake_pci <addr> <vendor> <device> <class> [iommu group]: minimal sysfs entry under $PCI_SYSFS
fake_pci() {
    local d="$PCI_SYSFS/$1"
    mkdir -p "$d"; echo "$2" >"$d/vendor"; echo "$3" >"$d/device"; echo "$4" >"$d/class"
    if [[ -n "${5:-}" ]]; then
        mkdir -p "$IOMMU_GROUPS_DIR/$5/devices"; ln -sfn "$IOMMU_GROUPS_DIR/$5" "$d/iommu_group"
        ln -sfn "$d" "$IOMMU_GROUPS_DIR/$5/devices/$1"
    fi
}
export PCI_SYSFS=/tmp/pcifake IOMMU_GROUPS_DIR=/tmp/iommufake
rm -rf "$PCI_SYSFS" "$IOMMU_GROUPS_DIR"
fake_pci 0000:05:00.0 0x10de 0x24b0 0x030000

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

# ------------------------------------------------------------- Driver catalog and SR-IOV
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

# ---------------------------------------------------------------- 2.2 fixes (blog comments)
# Passthrough rules match ids and skip bridges, so a NIC at a removed GPU's address stays free
reset_env
rm -rf "$PCI_SYSFS" "$IOMMU_GROUPS_DIR"
fake_pci 0000:01:00.0 0x10de 0x1ff0 0x030000 3
fake_pci 0000:05:00.0 0x10de 0x24b0 0x030000 7
fake_pci 0000:05:00.1 0x10de 0x228b 0x040300 7
fake_pci 0000:00:03.0 0x8086 0x1901 0x060400 7
export MOCK_LSPCI="$T1000$A4000"
out="$(installer --step 1 --yes --gpu 1)"; rc=$?
assert_eq "id-matched passthrough step1" "$rc" "0"
assert_file_contains "rule matches vendor and device" /etc/udev/rules.d/90-vfio-pci.rules \
    'KERNELS=="0000:05:00.0", ATTR{vendor}=="0x10de", ATTR{device}=="0x24b0", ATTR{driver_override}="vfio-pci"'
assert_file_contains "audio function bound" /etc/udev/rules.d/90-vfio-pci.rules 'KERNELS=="0000:05:00.1"'
assert_not_contains "bridge not bound" "$(cat /etc/udev/rules.d/90-vfio-pci.rules)" '0000:00:03.0'
assert_not_contains "no address-only rules" "$(cat /etc/udev/rules.d/90-vfio-pci.rules)" 'DRIVERS=="*"'
assert_not_contains "bridge note not in rules" "$(cat /etc/udev/rules.d/90-vfio-pci.rules)" 'Not binding'

# Re-selecting all GPUs or reducing to one GPU clears only managed passthrough.
(
    load_libs
    VFIO_RULES=/tmp/test-vfio.rules
    cp /etc/udev/rules.d/90-vfio-pci.rules "$VFIO_RULES"
    GPU_ADDR=(0000:01:00.0 0000:05:00.0)
    SELECTED=(0 1)
    DRY_RUN=true configure_passthrough >/dev/null
    assert_file_contains "dry-run keeps bindings" "$VFIO_RULES" "0000:05:00.0"
    configure_passthrough >/dev/null
    [[ ! -e "$VFIO_RULES" ]] && ok "all GPUs selected clears rules" || fail "all GPUs selected clears rules"
    cp /etc/udev/rules.d/90-vfio-pci.rules "$VFIO_RULES"
    sed -i '/^# End proxmox-vgpu-installer$/d' "$VFIO_RULES"
    echo '# manual entry' >>"$VFIO_RULES"
    GPU_ADDR=(0000:05:00.0)
    SELECTED=(0)
    configure_passthrough >/dev/null
    assert_eq "one GPU clears managed rules only" "$(cat "$VFIO_RULES")" "# manual entry"
    echo "$VFIO_HEADER" >"$VFIO_RULES"
    echo 'ACTION=="add", SUBSYSTEM=="pci", KERNELS=="0000:05:00.0", DRIVERS=="*", ATTR{driver_override}="vfio-pci"' >>"$VFIO_RULES"
    configure_passthrough >/dev/null
    [[ ! -e "$VFIO_RULES" ]] && ok "remove v2.1 address-only binding" || fail "remove v2.1 address-only binding"
    echo 'manual rule' >"$VFIO_RULES"
    configure_passthrough >/dev/null
    assert_eq "unmanaged rule file unchanged" "$(cat "$VFIO_RULES")" "manual rule"
)

# Uninstall removes the rules, reloads udev, rebuilds initramfs and lists manual vfio-pci ids lines
mkdir -p /tmp/modprobefake && echo 'options vfio-pci ids=10de:1c03,10de:10f1' >/tmp/modprobefake/vfio.conf
: >"$MOCK_LOG"
out="$(MODPROBE_D=/tmp/modprobefake installer --uninstall --yes)"
[[ ! -f /etc/udev/rules.d/90-vfio-pci.rules ]] && ok "uninstall removes passthrough rules" || fail "uninstall removes passthrough rules" "$out"
assert_contains "udev reloaded" "$(cat "$MOCK_LOG")" "udevadm control --reload-rules"
assert_contains "initramfs rebuilt after rule removal" "$(cat "$MOCK_LOG")" "update-initramfs -u -k all"
assert_contains "manual vfio ids reported" "$out" "ids=10de:1c03"

# Native + vgpu_unlock mix asks first (P4 showing P40 profiles); --yes answers no
reset_env
export MOCK_LSPCI="$P4$GTX1650"
out="$(installer --step 1 --yes --gpu 1,2)"; rc=$?
[[ $rc -ne 0 ]] && assert_contains "native+unlock mix refused by default" "$out" "natively supported card together" \
    || fail "native+unlock mix refused by default" "$out"

# Display mode check for workstation cards
reset_env
(
    load_libs
    A6000VGA='0000:06:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA102GL [RTX A6000] [10de:2230] (rev a1)\n'
    A6000DC='0000:06:00.0 3D controller [0302]: NVIDIA Corporation GA102GL [RTX A6000] [10de:2230] (rev a1)\n'
    export MOCK_LSPCI="$A6000VGA"; detect_gpus; SELECTED=(0)
    assert_contains "display mode warning" "$(check_display_mode 2>&1)" "displaymodeselector"
    export MOCK_LSPCI="$A6000DC"; detect_gpus; SELECTED=(0)
    assert_eq "no warning in display-off mode" "$(check_display_mode 2>&1)" ""
    export MOCK_LSPCI="$P4"; detect_gpus; SELECTED=(0)
    assert_eq "no warning for Pascal" "$(check_display_mode 2>&1)" ""
)

# --native-overrides: vgpu_unlock-rs with unlock = false, the driver is not patched
reset_env
export MOCK_LSPCI="$P4"
out="$(installer --step 1 --yes --native-overrides)"; rc=$?
assert_eq "native overrides step1" "$rc" "0"
assert_file_contains "unlock disabled" /etc/vgpu_unlock/config.toml "unlock = false"
assert_file_contains "preload drop-in" /etc/systemd/system/nvidia-vgpu-mgr.service.d/vgpu_unlock.conf "LD_PRELOAD="
assert_eq "native overrides stored" "$(sed -n 's/^NATIVE_OVERRIDES=//p' /var/lib/proxmox-vgpu-installer/state)" "true"
(
    load_libs; remove_vgpu_unlock >/dev/null 2>&1
    [[ ! -f /etc/vgpu_unlock/config.toml ]] && ok "managed config.toml removed" || fail "managed config.toml removed"
)
reset_env
export MOCK_LSPCI="$P4"
installer --step 1 --yes >/dev/null
[[ ! -d /opt/vgpu_unlock-rs ]] && ok "native without flag: no vgpu_unlock" || fail "native without flag: no vgpu_unlock"

# Auto-discovered driver files must be root-owned and not writable by others
(
    load_libs
    f=/tmp/trust.run; : >"$f"; chmod 644 "$f"
    trusted_file "$f" && ok "root-owned 644 file trusted" || fail "root-owned 644 file trusted"
    chmod 666 "$f"
    ! trusted_file "$f" && ok "world-writable file rejected" || fail "world-writable file rejected"
    chown 65534 "$f"; chmod 644 "$f"
    ! trusted_file "$f" && ok "non-root file rejected" || fail "non-root file rejected"
)
unset PCI_SYSFS IOMMU_GROUPS_DIR

# ------------------------------------------------------------- v2.2 additions
# Guest versions are complete and the offline release-note parser works.
assert_eq "every catalog release has Linux and Windows guest versions" \
    "$(awk -F'|' '!/^#/ && NF && ($6 == "" || $7 == "") { print $1 }' "$ROOT/data/drivers.tsv")" ""
if command -v python3 >/dev/null 2>&1; then
    parsed_table="$(python3 "$ROOT/tools/release_notes_table.py" "$ROOT/tests/fixtures/release_notes.html")"
    assert_contains "release-note table parser" "$parsed_table" "20.2|595.91.04|596.86|595.91.07"
    assert_contains "release-note parser handles missing guest slots implicitly" "$parsed_table" "20.1|595.71.03|596.36|595.71.05"
else
    echo "skip release-note parser tests (python3 missing)"
fi
assert_contains "merged catalog lists verified 19.6 branch" "$(installer --list-merged-drivers)" "19.6"
assert_contains "help lists mirror option" "$(installer --help)" "--mirror"
assert_file_contains "noVNC listens only on container loopback" "$ROOT/tools/browser-lxc/supervisor.sh" "127.0.0.1:6080"
assert_not_contains "noVNC is not bound to all interfaces" "$(cat "$ROOT/tools/browser-lxc/supervisor.sh")" "websockify --web /usr/share/novnc 6080"
[[ "$(awk -F'|' '!/^#/ && NF {print NF}' "$ROOT/data/merged.tsv" | sort -u)" == "12" ]] && ok "merged catalog has 12 columns with SHA256 fields" || fail "merged catalog has 12 columns with SHA256 fields"
[[ "$(awk -F'|' '!/^#/ && NF {print NF}' "$ROOT/data/drivers.tsv" | sort -u)" == "9" ]] && ok "driver catalog has 9 columns with SHA256 field" || fail "driver catalog has 9 columns with SHA256 field"

# OpenZFS 2.4: every new feature must block a downgrade to 6.x.
reset_env
(
    load_libs
    export MOCK_ROOTFS=zfs MOCK_ZPOOL_FEATURE=active
    for feature in block_cloning_endian dynamic_gang_header physical_rewrite; do
        zfs_blocks_kernel 6.14 && ok "zfs 2.4 feature $feature blocks 6.14" || fail "zfs 2.4 feature $feature blocks 6.14"
        ! zfs_blocks_kernel 7.0 && ok "zfs 2.4 feature $feature allows 7.0" || fail "zfs 2.4 feature $feature allows 7.0"
    done
)

# Secure Boot key backup: only key/cert, private permissions, idempotent.
reset_env
(
    load_libs
    STATE_DIR=/tmp/mokstate MOK_BACKUP_DIR=/tmp/mokstate/backup MOK_KEY=/tmp/mok.key MOK_CERT=/tmp/mok.pub
    rm -rf /tmp/mokstate /tmp/mok.key /tmp/mok.pub
    printf 'secret\n' >"$MOK_KEY"; printf 'cert\n' >"$MOK_CERT"
    backup_secure_boot_keys >/tmp/mok-out 2>&1 || true
    mapfile -t backups < <(find "$MOK_BACKUP_DIR" -name mok.key -type f 2>/dev/null || true)
    assert_eq "mok backup contains exactly one key" "${#backups[@]}" "1"
    if ((${#backups[@]} == 1)); then
        assert_eq "mok backup dir mode" "$(stat -c %a "$MOK_BACKUP_DIR")" "700"
        assert_eq "mok backup key mode" "$(stat -c %a "${backups[0]}")" "600"
        assert_eq "mok backup cert content" "$(cat "${backups[0]%mok.key}mok.pub")" "cert"
    fi
    out="$(backup_secure_boot_keys 2>&1)"
    assert_contains "mok backup idempotent" "$out" "already present"
)

# Old kernel cleanup: apt preview only, running and pinned kernels stay.
reset_env
(
    load_libs
    RUNNING_KERNEL=6.14.11-4-pve
    export MOCK_APT_AUTOREMOVE='Remv proxmox-kernel-6.14.11-4-pve [1]\nRemv proxmox-kernel-6.8.12-9-pve [1]\nRemv proxmox-headers-6.8.12-9-pve [1]\nRemv proxmox-kernel-6.11.0-1-pve [1]\nRemv some-other [1]\n'
    export MOCK_PBT_KERNEL_LIST='Pinned kernel:\n6.11.0-1-pve\n'
    out="$(printf 'y\n' | cleanup_old_kernels 2>&1)"
    log="$(cat "$MOCK_LOG")"
    assert_contains "cleanup previews old kernel" "$out" "proxmox-kernel-6.8.12-9-pve"
    assert_contains "cleanup purges old kernel and headers" "$log" "apt-get purge -y -- proxmox-kernel-6.8.12-9-pve proxmox-headers-6.8.12-9-pve"
    assert_not_contains "cleanup keeps running kernel" "$log" "purge -y -- proxmox-kernel-6.14.11-4-pve"
    assert_not_contains "cleanup keeps pinned kernel" "$log" "purge -y -- proxmox-kernel-6.11.0-1-pve"
    assert_not_contains "cleanup ignores unrelated packages" "$log" "purge -y -- some-other"
    : >"$MOCK_LOG"
    DRY_RUN=true cleanup_old_kernels >/dev/null 2>&1
    assert_not_contains "cleanup dry-run does not purge" "$(cat "$MOCK_LOG")" "apt-get purge"
)

# Interactive GPU override accepts unlock/native answers; no answer still refuses.
reset_env
(
    load_libs
    export MOCK_LSPCI="$A4000"
    select_gpus >/tmp/gpu-override-u.log 2>&1 <<<'u'
    assert_eq "interactive override Yes" "$VGPU_SUPPORT" "Yes"
    select_gpus >/tmp/gpu-override-n.log 2>&1 <<<'n'
    assert_eq "interactive override Native" "$VGPU_SUPPORT" "Native"
    select_gpus >/tmp/gpu-override-a.log 2>&1 <<<''
    assert_eq "interactive override abort leaves unsupported" "$VGPU_SUPPORT" ""
)

# FastAPI-DLS healthcheck verifies with the generated certificate and reports failure.
reset_env
(
    load_libs
    DLS_DIR=/tmp/dls-test DLS_COMPOSE=/tmp/dls-test/docker-compose.yml LICENSE_OUT_DIR=/tmp/lic-test
    rm -rf "$DLS_DIR" "$LICENSE_OUT_DIR"; mkdir -p "$LICENSE_OUT_DIR"
    printf 'cert\n' >"$LICENSE_OUT_DIR/fastapi-dls.crt"
    : >"$MOCK_LOG"
    check_dls_health 127.0.0.1 8443 1 >/tmp/dls-health.log 2>&1
    assert_eq "dls healthy exit" "$?" "0"
    log="$(cat "$MOCK_LOG")"
    assert_contains "dls curl pins certificate" "$log" "curl -fsS --max-time 5 --cacert $LICENSE_OUT_DIR/fastapi-dls.crt https://127.0.0.1:8443/-/health"
    assert_not_contains "dls curl is not insecure" "$log" " -k "
    export MOCK_HEALTH_RC=22
    check_dls_health 127.0.0.1 8443 1 >/tmp/dls-health-fail.log 2>&1 && fail "dls health failure detected" || ok "dls health failure detected"
    assert_contains "dls failure gives hint" "$(cat /tmp/dls-health-fail.log)" "healthcheck failed"
    unset MOCK_HEALTH_RC
    warn="$(DRIVER_BRANCH=18.0 warn_dls_compat 18.0 2>&1)"
    assert_contains "dls 18+ warning mentions upstream patcher" "$warn" "gridd-unlock-patcher"
    assert_eq "dls 17 warning empty" "$(warn_dls_compat 17.0 2>&1)" ""
)

# Mirror metadata, downloads, guest drivers and HTML challenge rejection.
if ! command -v python3 >/dev/null 2>&1; then
    echo "skip mirror and LXC metadata tests (python3 missing)"
else
reset_env
(
    load_libs
    export MIRROR_FIXTURE="$ROOT/tests/fixtures/mirror.json" MIRROR_DL_BASE="https://mirror.invalid/p"
    export MOCK_CURL_MODE=ok WORK_DIR=/tmp/mirrorwork STATE_DIR=/tmp/mirrorstate STATE_FILE=/tmp/mirrorstate/state DLS_HEALTH_RETRIES=1
    rm -rf "$WORK_DIR" "$STATE_DIR"; mkdir -p "$WORK_DIR"
    mock_sha="$(printf 'mock driver content\n' | sha256sum | awk '{print $1}')"
    printf 'mock driver content\n' >/tmp/mockpulled
    spec="$(mirror_resolve_host 20.1 595.71.03)"
    assert_contains "mirror host resolves original run" "$spec" "|run|NVIDIA-Linux-x86_64-595.71.03-vgpu-kvm.run"
    guest="$(mirror_resolve_guest 20.1 595.71.03 linux 595.71.05)"
    assert_contains "mirror guest resolves linux" "$guest" "NVIDIA-Linux-x86_64-595.71.05-grid.run"
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/direct.run" run "$mock_sha" >/tmp/mirror-direct.log 2>&1
    assert_file_contains "mirror download writes destination" /tmp/mirrorwork/direct.run "mock driver content"
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/bad.run" run "$(printf 'not-the-hash' | sha256sum | awk '{print $1}')" >/tmp/mirror-bad.log 2>&1 && fail "mirror rejects wrong SHA256" || ok "mirror rejects wrong SHA256"
    [[ ! -e /tmp/mirrorwork/bad.run ]] && ok "wrong hash leaves no run file" || fail "wrong hash leaves no run file"
    : >"$MOCK_LOG"
    ( DRIVER_BRANCH=20.1 C_HOST=595.71.03 C_MD5="" MIRROR_MODE=true MOCK_CURL_MODE=ok; unset DRIVER_SHA256; obtain_driver >/tmp/mirror-nohash.log 2>&1 ) && fail "mirror refuses missing SHA256" || ok "mirror refuses missing SHA256"
    assert_contains "missing hash gives clear error" "$(cat /tmp/mirror-nohash.log)" "no pinned SHA256"
    [[ ! -e "$WORK_DIR/NVIDIA-Linux-x86_64-595.71.03-vgpu-kvm.run" ]] && ok "missing hash downloads nothing" || fail "missing hash downloads nothing"
    : >"$MOCK_LOG"
    DRIVER_BRANCH=20.1 C_HOST=595.71.03 C_MD5="" MOCK_CURL_MODE=ok MIRROR_MODE=true DRIVER_SHA256="$mock_sha"
    obtain_driver >/tmp/mirror-obtain.log 2>&1
    assert_eq "obtain_driver via mirror exit" "$?" "0"
    [[ -f "$WORK_DIR/NVIDIA-Linux-x86_64-595.71.03-vgpu-kvm.run" ]] && ok "mirror host driver saved under catalog filename" || fail "mirror host driver saved under catalog filename"
    assert_contains "mirror opt-in URL used" "$(cat "$MOCK_LOG")" "https://mirror.invalid/p/20.1/"
    DRIVER_BRANCH=20.1 C_HOST=595.71.03 C_GUEST_LINUX=595.71.05 C_GUEST_WIN=596.36 GUEST_DRIVERS_MODE=both MIRROR_MODE=true
    download_guest_drivers >/tmp/guest-dl.log 2>&1
    assert_eq "guest drivers from mirror exit" "$?" "0"
    [[ -s "$WORK_DIR/guest-drivers/20.1/NVIDIA-Linux-x86_64-595.71.05-grid.run" ]] && ok "linux guest driver downloaded" || fail "linux guest driver downloaded"
    [[ -s "$WORK_DIR/guest-drivers/20.1/596.36_grid_win10_win11_server2022_dch_64bit_international.exe" ]] && ok "windows guest driver downloaded" || fail "windows guest driver downloaded"
    export MOCK_CURL_MODE=html LXC_FALLBACK_MODE=false ASSUME_YES=true
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/html.run" run "$mock_sha" >/tmp/mirror-html.log 2>&1 && fail "HTML mirror response rejected" || ok "HTML mirror response rejected"
    [[ ! -e /tmp/mirrorwork/html.run && ! -e /tmp/mirrorwork/html.run.part ]] && ok "HTML response leaves no partial file" || fail "HTML response leaves no partial file"

    # Browser-LXC fallback: mocked container creation, pull back, reuse and HTML rejection.
    export MOCK_CURL_MODE=html MOCK_PCT_DIR=/tmp/mock-pct-lxc LXC_FALLBACK_MODE=true ASSUME_YES=true
    export LXC_BROWSER_POLL_ATTEMPTS=1 LXC_BROWSER_POLL_INTERVAL=0 STATE_DIR=/tmp/lxcstate MOCK_PCT_PULL_SOURCE=/tmp/mockpulled
    rm -rf "$MOCK_PCT_DIR" "$STATE_DIR" /tmp/mirrorwork/lxc.run /tmp/mirrorwork/lxc.run.part; mkdir -p "$STATE_DIR"
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/lxc.run" run "$mock_sha" >/tmp/lxc-fallback.log 2>&1
    assert_eq "lxc fallback succeeds with mock" "$?" "0"
    assert_file_contains "lxc fallback pulls file" /tmp/mirrorwork/lxc.run "mock driver content"
    assert_contains "lxc container created on first use" "$(cat "$MOCK_LOG")" "pct create 9000"
    : >"$MOCK_LOG"; rm -f /tmp/mirrorwork/lxc2.run
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/lxc2.run" run "$mock_sha" >/tmp/lxc-reuse.log 2>&1
    assert_eq "lxc reuse succeeds" "$?" "0"
    assert_contains "lxc reuses existing container" "$(cat "$MOCK_LOG")" "pct exec 9000"
    assert_not_contains "lxc does not create second container" "$(cat "$MOCK_LOG")" "pct create"
    rm -f /tmp/mirrorwork/lxc-badhash.run /tmp/mirrorwork/lxc-badhash.run.part
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/lxc-badhash.run" run "$(printf 'wrong\n' | sha256sum | awk '{print $1}')" >/tmp/lxc-badhash.log 2>&1 && fail "lxc pull rejects wrong SHA256" || ok "lxc pull rejects wrong SHA256"
    [[ ! -e /tmp/mirrorwork/lxc-badhash.run && ! -e /tmp/mirrorwork/lxc-badhash.run.part ]] && ok "lxc wrong hash cleaned up" || fail "lxc wrong hash cleaned up"
    printf '<!doctype html><html>CrowdSec Challenge</html>\n' >/tmp/pulled-html
    export MOCK_PCT_PULL_SOURCE=/tmp/pulled-html
    rm -f /tmp/mirrorwork/lxc3.run /tmp/mirrorwork/lxc3.run.part
    mirror_download_asset "https://mirror.invalid/file" "/tmp/mirrorwork/lxc3.run" run "$mock_sha" >/tmp/lxc-html.log 2>&1 && fail "lxc HTML pull rejected" || ok "lxc HTML pull rejected"
    [[ ! -e /tmp/mirrorwork/lxc3.run && ! -e /tmp/mirrorwork/lxc3.run.part ]] && ok "lxc rejected pull cleaned up" || fail "lxc rejected pull cleaned up"
    unset MOCK_PCT_PULL_SOURCE
)
fi

# Experimental merged-driver builder orchestration with a fake local patcher repository.
reset_env
if command -v git >/dev/null 2>&1 && command -v /usr/bin/git >/dev/null 2>&1; then
(
    load_libs
    export WORK_DIR=/tmp/mergedwork STATE_DIR=/tmp/mergedstate STATE_FILE=/tmp/mergedstate/state LOG_FILE=/tmp/merged-installer.log MOCK_LOG=/tmp/merged-mock.log
    MERGED_DIR=/tmp/mergedwork/merged
    # shellcheck disable=SC2329  # called by run_merged_driver in lib/merged.sh
    load_selection_state() { VGPU_SUPPORT=Native; NATIVE_OVERRIDES=false; SUPPORTED_BRANCHES=""; }
    rm -rf "$WORK_DIR" "$STATE_DIR" /tmp/fake-patcher /tmp/fake-merged.tsv /tmp/realgitbin
    mkdir -p "$WORK_DIR" "$STATE_DIR" /tmp/fake-patcher /tmp/realgitbin
    ln -s /usr/bin/git /tmp/realgitbin/git
    (
        cd /tmp/fake-patcher || exit 1
        /usr/bin/git init -q
        /usr/bin/git config user.email test@example.invalid
        /usr/bin/git config user.name Test
        cat >patch.sh <<'PATCH'
#!/bin/bash
printf 'fake-patch args=%s\n' "$*" >patch-args.txt
cat >fake-patched.run <<'RUN'
#!/bin/sh
printf 'driver-install %s %s\n' "$(basename "$0")" "$*" >> "$MOCK_LOG"
RUN
chmod +x fake-patched.run
PATCH
        /usr/bin/git add patch.sh
        /usr/bin/git commit -q -m fake-patcher
    )
    sha="$(cd /tmp/fake-patcher && /usr/bin/git rev-parse HEAD)"
    vgpu="NVIDIA-Linux-x86_64-580.159.01-vgpu-kvm.run"
    gnrl="NVIDIA-Linux-x86_64-580.159.03.run"
    grid="NVIDIA-Linux-x86_64-580.159.03-grid.run"
    : >"$WORK_DIR/$vgpu"
    : >"$WORK_DIR/$gnrl"
    chmod 644 "$WORK_DIR"/*.run
    sha_vgpu="$(sha256sum "$WORK_DIR/$vgpu" | awk '{print $1}')"
    sha_gnrl="$(sha256sum "$WORK_DIR/$gnrl" | awk '{print $1}')"
    printf '99.1|/tmp/fake-patcher|fakebranch|%s|%s|%s|%s|%s|%s||vgpu-kvm general-merge|fake test\n' \
        "$sha" "$vgpu" "$sha_vgpu" "$gnrl" "$sha_gnrl" "$grid" >/tmp/fake-merged.tsv
    printf '99.1|/tmp/fake-patcher|fakebranch|%s|%s||%s|%s|%s||vgpu-kvm general-merge|no vgpu hash\n' \
        "$sha" "$vgpu" "$gnrl" "$sha_gnrl" "$grid" >/tmp/fake-merged-nohash.tsv
    : >"$MOCK_LOG"
    MERGED_CATALOG=/tmp/fake-merged.tsv MERGED_RELEASE=99.1 MERGED_MODE=vgpu-kvm MERGED_INSTALL=true
    state_set STEP "2"; state_set VGPU_SUPPORT Native; state_set SELECTED_GPUS ""; state_set NEEDS_SRIOV false; state_set NATIVE_OVERRIDES false
    PATH="/tmp/realgitbin:$PATH" run_merged_driver >/tmp/merged-run.log 2>&1
    assert_eq "merged builder exit" "$?" "0"
    assert_contains "merged builder reports output" "$(cat /tmp/merged-run.log)" "Merged output ready"
    assert_contains "merged builder calls patcher with mode" "$(cat "$WORK_DIR/merged/fakebranch/patch-args.txt" 2>/dev/null)" "--repack vgpu-kvm"
    assert_contains "merged builder installs patched run" "$(cat "$MOCK_LOG")" "driver-install fake-patched.run --dkms -m=kernel -s"
    assert_eq "merged branch stored" "$(state_get MERGED_BRANCH)" "fakebranch"
    rm -rf "$WORK_DIR/merged" "$WORK_DIR/merged-nohash"
    MERGED_DIR=/tmp/mergedwork/merged-nohash MERGED_CATALOG=/tmp/fake-merged-nohash.tsv PATH="/tmp/realgitbin:$PATH" run_merged_driver >/tmp/merged-nohash.log 2>&1
    assert_eq "merged builder refuses missing input SHA256" "$?" "1"
    assert_contains "merged missing hash error" "$(cat /tmp/merged-nohash.log)" "Missing or invalid SHA256 for VGPU"
    [[ ! -e "$WORK_DIR/merged-nohash/fakebranch/patch-args.txt" ]] && ok "merged patcher not run without hash" || fail "merged patcher not run without hash"
    MERGED_DIR=/tmp/mergedwork/merged MERGED_CATALOG=/tmp/fake-merged.tsv
    rm -rf "$WORK_DIR/merged"
    DRY_RUN=true PATH="/tmp/realgitbin:$PATH" run_merged_driver >/tmp/merged-dry.log 2>&1
    [[ ! -e "$WORK_DIR/merged/fakebranch" ]] && ok "merged dry-run clones nothing" || fail "merged dry-run clones nothing"
)
else
    echo "skip merged-driver test (git missing)"
fi

PASS="$(grep -c '^ok' "$RESULTS")" FAIL="$(grep -c '^fail' "$RESULTS")"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
