# shellcheck shell=bash
# FastAPI-DLS licensing container: install, reinstall, remove, status (#4, #13, #20, #24).

DLS_CONTAINER=wvthoog-fastapi-dls
DLS_IMAGE="${DLS_IMAGE:-collinwebdesigns/fastapi-dls:latest}"
DLS_DIR=/opt/docker/fastapi-dls
DLS_COMPOSE="$DLS_DIR/docker-compose.yml"
LICENSE_OUT_DIR="$SCRIPT_DIR/licenses"

docker_compose() {
    if docker compose version >/dev/null 2>&1; then
        docker compose "$@"
    elif have docker-compose; then
        docker-compose "$@"
    else
        die "Neither 'docker compose' nor 'docker-compose' is available"
    fi
}

install_docker() {
    if have docker && docker info >/dev/null 2>&1; then
        log_note "Docker is already installed"
        return 0
    fi
    ensure_packages ca-certificates curl
    if [[ "$DRY_RUN" != true ]]; then
        install -m 0755 -d /etc/apt/keyrings   # missing directory broke the old installer
        curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
            || die "Could not download the Docker repository key"
        chmod a+r /etc/apt/keyrings/docker.asc
    fi
    write_file /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $DEBIAN_CODENAME stable
EOF
    run_or_die "Updating package lists" apt-get update
    ensure_packages docker-ce docker-ce-cli containerd.io docker-compose-plugin
}

# Docker's iptables rules break Proxmox SDN SNAT (#20)
configure_docker_networking() {
    local sdn=false
    [[ -d /etc/pve/sdn ]] && [[ -n "$(ls -A /etc/pve/sdn 2>/dev/null)" ]] && sdn=true
    if [[ "$sdn" == true ]]; then
        log_warn "Proxmox SDN configuration detected. Docker's iptables rules break SDN SNAT."
    fi
    ask_yn "Disable Docker iptables management (recommended when using SDN/firewall)?" "$([[ $sdn == true ]] && echo y || echo n)" || return 0
    local cfg=/etc/docker/daemon.json
    if [[ "$DRY_RUN" == true ]]; then
        log_note "[dry-run] would set \"iptables\": false in $cfg"
        return 0
    fi
    mkdir -p /etc/docker
    python3 - "$cfg" <<'PY' || die "Could not update /etc/docker/daemon.json"
import json, os, sys
path = sys.argv[1]
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path) as f:
        data = json.load(f)
data["iptables"] = False
with open(path, "w") as f:
    json.dump(data, f, indent=4)
    f.write("\n")
PY
    run "Restarting Docker" systemctl restart docker || log_warn "Restart Docker (or reboot) to apply daemon.json"
    log_info "Docker iptables management disabled; published ports keep working via docker-proxy"
}

dls_installed() {
    have docker && docker ps -a --format '{{.Names}}' 2>/dev/null | grep_q -x "$DLS_CONTAINER"
}

install_licensing() {
    local branch="${DRIVER_BRANCH:-$(state_get DRIVER_BRANCH)}"
    if [[ -n "$branch" ]] && version_ge "${branch%%.*}" 18; then
        log_warn "vGPU $branch: FastAPI-DLS only licenses 17.x and older guest drivers out of the box."
        log_hint "Newer releases need additional guest-side changes that this script does not apply."
        log_hint "See https://git.collinwebdesigns.de/oscar.krause/fastapi-dls for the current status."
        ask_yn "Install FastAPI-DLS anyway?" n || return 0
    fi

    install_docker
    configure_docker_networking

    local port timezone host
    port="$(ask "Port for FastAPI-DLS (not 80/443/8006)" "${DLS_PORT:-8443}")"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        die "Invalid port '$port'"
    fi
    [[ "$port" == 80 || "$port" == 443 || "$port" == 8006 ]] && die "Port $port is used by Proxmox"
    host="$(ask "Address the VMs use to reach this host" "$(hostname -I 2>/dev/null | awk '{print $1}')")"
    timezone="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    timezone="${timezone:-UTC}"
    log_note "Host timezone is $timezone. VMs must use the same timezone or leases fail (#24)."

    if [[ "$DRY_RUN" != true ]]; then
        mkdir -p "$DLS_DIR/cert"
        if [[ ! -f "$DLS_DIR/cert/instance.private.pem" ]]; then
            openssl genrsa -out "$DLS_DIR/cert/instance.private.pem" 2048 >>"$LOG_FILE" 2>&1
            openssl rsa -in "$DLS_DIR/cert/instance.private.pem" -outform PEM -pubout \
                -out "$DLS_DIR/cert/instance.public.pem" >>"$LOG_FILE" 2>&1
        fi
        # Certificate with the VM-facing address in subjectAltName, so clients can verify it
        local san="DNS:$host"
        [[ "$host" =~ ^[0-9.]+$ || "$host" == *:* ]] && san="IP:$host"
        if [[ ! -f "$DLS_DIR/cert/webserver.crt" ]] \
            || ! openssl x509 -in "$DLS_DIR/cert/webserver.crt" -noout -ext subjectAltName 2>/dev/null | grep_q -- "${san#*:}"; then
            openssl req -x509 -nodes -days 3650 -newkey rsa:2048 -subj "/CN=$host" -addext "subjectAltName=$san" \
                -keyout "$DLS_DIR/cert/webserver.key" -out "$DLS_DIR/cert/webserver.crt" >>"$LOG_FILE" 2>&1 \
                || die "Could not create the FastAPI-DLS web certificate"
        fi
        mkdir -p "$LICENSE_OUT_DIR"
        cp "$DLS_DIR/cert/webserver.crt" "$LICENSE_OUT_DIR/fastapi-dls.crt"
    fi

    write_file "$DLS_COMPOSE" <<EOF
# Managed by proxmox-vgpu-installer
x-dls-variables: &dls-variables
  TZ: $timezone
  DLS_URL: $host
  DLS_PORT: $port
  LEASE_EXPIRE_DAYS: 90
  DATABASE: sqlite:////app/database/db.sqlite
  DEBUG: "false"

services:
  $DLS_CONTAINER:
    image: $DLS_IMAGE
    restart: always
    container_name: $DLS_CONTAINER
    environment:
      <<: *dls-variables
    ports:
      - "$port:443"
    volumes:
      - $DLS_DIR/cert:/app/cert
      - dls-db:/app/database
    logging:
      driver: json-file
      options:
        max-file: "5"
        max-size: "10m"

volumes:
  dls-db:
EOF
    run_or_die "Pulling $DLS_IMAGE" docker_compose -f "$DLS_COMPOSE" pull
    run_or_die "Starting FastAPI-DLS" docker_compose -f "$DLS_COMPOSE" up -d

    write_file "$LICENSE_OUT_DIR/license_linux.sh" 0755 <<EOF
#!/bin/bash
# Fetch a vGPU client token from FastAPI-DLS on $host:$port
# Keep fastapi-dls.crt next to this script: it is used to verify the server.
set -e
cd "\$(dirname "\$0")"
mkdir -p /etc/nvidia/ClientConfigToken
curl --cacert fastapi-dls.crt -fL "https://$host:$port/-/client-token" \\
  -o "/etc/nvidia/ClientConfigToken/client_configuration_token_\$(date '+%d-%m-%Y-%H-%M-%S').tok"
systemctl restart nvidia-gridd
sleep 5
nvidia-smi -q | grep -i "License"
EOF
    write_file "$LICENSE_OUT_DIR/license_windows.ps1" <<EOF
# Fetch a vGPU client token from FastAPI-DLS on ${host}:${port} (run as Administrator)
# Keep fastapi-dls.crt next to this script: it is used to verify the server.
\$cert = Join-Path \$PSScriptRoot "fastapi-dls.crt"
\$dir = "C:\\Program Files\\NVIDIA Corporation\\vGPU Licensing\\ClientConfigToken"
New-Item -ItemType Directory -Force -Path \$dir | Out-Null
curl.exe --cacert "\$cert" -fL "https://${host}:${port}/-/client-token" -o "\$dir\\client_configuration_token_\$(Get-Date -f 'dd-MM-yy-HH-mm-ss').tok"
Restart-Service NVDisplay.ContainerLocalSystem
Start-Sleep -Seconds 5
& nvidia-smi -q | Select-String "License"
EOF
    state_set DLS_PORT "$port"
    log_info "Licensing server running on https://$host:$port"
    log_note "Copy license_linux.sh or license_windows.ps1 together with fastapi-dls.crt from $LICENSE_OUT_DIR into each VM and run it."
}

remove_licensing() {
    if [[ -f "$DLS_COMPOSE" ]]; then
        run "Stopping FastAPI-DLS" docker_compose -f "$DLS_COMPOSE" down -v || true
    fi
    if dls_installed; then
        run "Removing container $DLS_CONTAINER" docker rm -f -v "$DLS_CONTAINER" || true
    fi
    have docker && run "Removing license database volume" docker volume rm -f dls-db fastapi-dls_dls-db || true
    if ask_yn "Also delete certificates in $DLS_DIR?" n; then
        run "Removing $DLS_DIR" rm -rf "$DLS_DIR"
    fi
    run "Removing generated license scripts" rm -f "$LICENSE_OUT_DIR/license_linux.sh" "$LICENSE_OUT_DIR/license_windows.ps1" "$LICENSE_OUT_DIR/fastapi-dls.crt"
    log_info "Licensing server removed (Docker itself is left installed)"
}

licensing_menu() {
    local status="not installed"
    dls_installed && status="installed"
    printf '\n'
    log_info "FastAPI-DLS licensing server: $status"
    echo "    1) Install"
    echo "    2) Reinstall (keeps certificates)"
    echo "    3) Remove"
    echo "    4) Status"
    echo "    5) Back"
    case "$(ask "Choice" 1)" in
        1) install_licensing ;;
        2) remove_licensing_keep_certs; install_licensing ;;
        3) remove_licensing ;;
        4) if dls_installed; then docker ps -a --filter "name=$DLS_CONTAINER"; else log_note "Not installed"; fi ;;
        *) return 0 ;;
    esac
}

remove_licensing_keep_certs() {
    [[ -f "$DLS_COMPOSE" ]] && { run "Stopping FastAPI-DLS" docker_compose -f "$DLS_COMPOSE" down || true; }
    dls_installed && { run "Removing container" docker rm -f "$DLS_CONTAINER" || true; }
    return 0
}
