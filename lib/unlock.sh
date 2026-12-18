# shellcheck shell=bash
# vgpu_unlock-rs: build, systemd drop-ins and profile overrides.

VGPU_UNLOCK_REPO="${VGPU_UNLOCK_REPO:-https://github.com/mbilker/vgpu_unlock-rs.git}"
VGPU_UNLOCK_DIR=/opt/vgpu_unlock-rs
VGPU_UNLOCK_LIB="$VGPU_UNLOCK_DIR/target/release/libvgpu_unlock_rs.so"
PROFILE_OVERRIDE=/etc/vgpu_unlock/profile_override.toml

install_vgpu_unlock() {
    ensure_packages git build-essential curl ca-certificates

    if [[ -d "$VGPU_UNLOCK_DIR/.git" ]]; then
        run "Updating vgpu_unlock-rs" git -C "$VGPU_UNLOCK_DIR" pull --ff-only || log_warn "Could not update vgpu_unlock-rs; using local copy"
    else
        [[ "$DRY_RUN" == true ]] || rm -rf "$VGPU_UNLOCK_DIR"
        run_or_die "Downloading vgpu_unlock-rs" git clone --depth 1 "$VGPU_UNLOCK_REPO" "$VGPU_UNLOCK_DIR"
    fi

    # Rust: use the distro toolchain when recent enough, otherwise rustup into /root/.cargo.
    # Calling cargo by absolute path fixes the old "source ~/.cargo/env" subshell bug.
    local cargo=""
    if [[ -x "${HOME:-/root}/.cargo/bin/cargo" ]]; then
        cargo="${HOME:-/root}/.cargo/bin/cargo"
    else
        run_or_die "Installing Rust toolchain (rustup, minimal profile)" \
            sh -c 'curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal'
        cargo="${HOME:-/root}/.cargo/bin/cargo"
    fi

    run_or_die "Building vgpu_unlock-rs" "$cargo" build --release --manifest-path "$VGPU_UNLOCK_DIR/Cargo.toml"
    if [[ "$DRY_RUN" != true && ! -f "$VGPU_UNLOCK_LIB" ]]; then
        die "Build finished but $VGPU_UNLOCK_LIB is missing (this caused 'cannot be preloaded' errors, #31)."
    fi

    local unit
    for unit in nvidia-vgpud nvidia-vgpu-mgr; do
        write_file "/etc/systemd/system/$unit.service.d/vgpu_unlock.conf" <<EOF
# Managed by proxmox-vgpu-installer
[Service]
Environment=LD_PRELOAD=$VGPU_UNLOCK_LIB
EOF
    done
    install_profile_override_template
    run "Reloading systemd" systemctl daemon-reload || true
    log_info "vgpu_unlock-rs installed"
}

# Template with the most requested overrides, e.g. disabling the 60 fps limiter (#19).
install_profile_override_template() {
    [[ -s "$PROFILE_OVERRIDE" ]] && { log_note "Keeping existing $PROFILE_OVERRIDE"; return 0; }
    write_file "$PROFILE_OVERRIDE" <<'EOF'
# vgpu_unlock-rs profile overrides. Restart the VM after editing.
# Find profile names with: mdevctl types
# Docs: https://github.com/mbilker/vgpu_unlock-rs#profile-override-configuration-file
#
# Example: remove the 60 fps frame rate limiter and allow 2560x1440 on nvidia-259
#
# [profile.nvidia-259]
# frl_enabled = 0          # 0 = disable frame rate limiter (fixes "locked to 60 Hz")
# max_pixels = 3686400     # width * height, e.g. 2560 * 1440
# num_displays = 1
# display_width = 2560
# display_height = 1440
# cuda_enabled = 1
#
# Per-VM override (key is the mdev UUID, Proxmox uses 00000000-0000-0000-0000-000000000<vmid>):
# [mdev.00000000-0000-0000-0000-000000000100]
# frl_enabled = 0
EOF
}

remove_vgpu_unlock() {
    run "Removing vgpu_unlock-rs" rm -rf "$VGPU_UNLOCK_DIR"
    run "Removing systemd drop-ins" rm -f /etc/systemd/system/nvidia-vgpud.service.d/vgpu_unlock.conf \
        /etc/systemd/system/nvidia-vgpu-mgr.service.d/vgpu_unlock.conf
    run "Reloading systemd" systemctl daemon-reload || true
}
