#!/usr/bin/env bash
# Matrix node installer/checker (v1.3.2)
# Synapse + PostgreSQL + Caddy + Coturn + LiveKit + lk-jwt-service
#
# Usage:
#   sudo bash ./<this-script> install [--force] [--yes]
#   sudo bash ./<this-script> check
#   sudo bash ./<this-script> sync-certs
#   sudo bash ./<this-script> enable-timer
#   sudo bash ./<this-script> user USERNAME
#   sudo bash ./<this-script> admin USERNAME
#   sudo bash ./<this-script> backup
#   sudo bash ./<this-script> restore [ARCHIVE]
#
# Keep this script beside docker-compose.yml. Restore only trusted full backups.
# File-only archives are for manual recovery and cannot be used with restore.
# A restore requires space for both databases. The previous database is retained.
# Pin the Synapse image before updating if you need to roll back its version.
# Environment overrides: DOMAIN, PUBLIC_IP, LOCAL_IP, SSH_PORT_CFG, SKIP_DNS_CHECK,
# COTURN_SELF_SIGNED, SWAP_SIZE_MB, ALLOW_FILE_ONLY_BACKUP, *_VERSION.

set -Eeuo pipefail
umask 077

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
WORKDIR="$(dirname "$SCRIPT_PATH")"
STATE_DIR="${WORKDIR}/.matrix-node-state"
BACKUP_DIR="${WORKDIR}/.backups"
RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ').$$"
RUN_DIR="${STATE_DIR}/runs/${RUN_ID}"
RUN_LOG="${RUN_DIR}/install.log"

FORCE=false
ASSUME_YES=false
SSH_PORT=""
DOMAIN="${DOMAIN:-}"
PUBLIC_IP="${PUBLIC_IP:-}"
LOCAL_IP="${LOCAL_IP:-}"
COTURN_EXTERNAL=""
SSH_PORT_CFG="${SSH_PORT_CFG:-}"
SKIP_DNS_CHECK="${SKIP_DNS_CHECK:-false}"
COTURN_SELF_SIGNED="${COTURN_SELF_SIGNED:-false}"
SWAP_SIZE_MB="${SWAP_SIZE_MB:-2048}"
ALLOW_FILE_ONLY_BACKUP="${ALLOW_FILE_ONLY_BACKUP:-false}"

# Pin SYNAPSE_VERSION and LIVEKIT_VERSION to replace their mutable latest tags.
# This configuration uses standalone JWT. Starting at 0.11.0 the service requires
# a registered Matrix application service. Do not switch this image to latest.
SYNAPSE_VERSION="${SYNAPSE_VERSION:-latest}"
POSTGRES_VERSION="${POSTGRES_VERSION:-16-alpine}"
COTURN_VERSION="${COTURN_VERSION:-4.6.3}"
LIVEKIT_VERSION="${LIVEKIT_VERSION:-latest}"
LK_JWT_VERSION="${LK_JWT_VERSION:-0.10.1}"
CADDY_VERSION="${CADDY_VERSION:-2}"

# Runtime state
declare -a CLEANUP_PATHS=()
declare -a RECREATE_SERVICES=()
HEALTH_ERRORS=0

if [[ -t 2 ]]; then
    C_INFO='\033[0;32m'
    C_WARN='\033[0;33m'
    C_ERROR='\033[0;31m'
    C_STEP='\033[0;34m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_INFO=''
    C_WARN=''
    C_ERROR=''
    C_STEP=''
    C_BOLD=''
    C_RESET=''
fi

# Logs go to stderr so that functions used inside $(...) (for example
# create_backup) never mix messages into their captured stdout.
log_line() {
    local color="$1" level="$2"
    shift 2
    printf '%b[%s] %-5s:%b %s\n' "$color" "$(date '+%H:%M:%S')" "$level" "$C_RESET" "$*" >&2
}
log_info()  { log_line "$C_INFO" INFO "$@"; }
log_warn()  { log_line "$C_WARN" WARN "$@"; }
log_error() { log_line "$C_ERROR" ERROR "$@"; }
log_step()  { log_line "$C_STEP" STEP "$@"; }
die()       { log_error "$@"; exit 1; }

on_error() {
    local rc="$1" line="$2" command="$3"
    log_error "Command failed (exit=${rc}) at line ${line}: ${command:0:160}"
    return "$rc"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

cleanup() {
    local path
    for path in ${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}; do
        if [[ -n "$path" ]]; then
            rm -rf -- "$path"
        fi
    done
    return 0
}
trap cleanup EXIT

confirm() {
    local prompt="${1:-Continue?}" reply
    if [[ "$ASSUME_YES" == true ]]; then
        return 0
    fi
    read -r -p "$(printf '%b%s [y/N]: %b' "$C_BOLD" "$prompt" "$C_RESET")" reply
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

init_run() {
    mkdir -p "$RUN_DIR" "$BACKUP_DIR"
    chmod 700 "$STATE_DIR" "$RUN_DIR" "$BACKUP_DIR"
    touch "$RUN_LOG"
    chmod 600 "$RUN_LOG"
    printf '%s\n' "$RUN_ID" > "${STATE_DIR}/latest-run"
    # Remove staging directories left behind by an interrupted earlier run.
    find "$BACKUP_DIR" -maxdepth 1 -type d -name '.stage.*' -mmin +1440 \
        -exec rm -rf -- {} + 2>/dev/null || true
}

# Serialises changes to the node. Mode "skip" returns 1 when busy, "die" aborts.
acquire_lock() {
    local on_busy="${1:-die}"
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    exec 9>"${STATE_DIR}/.lock"
    if ! flock -n 9; then
        if [[ "$on_busy" == skip ]]; then
            return 1
        fi
        die "Another run is in progress (lock: ${STATE_DIR}/.lock)."
    fi
}

check_root() {
    [[ $EUID -eq 0 ]] || die "Run as root: sudo bash $SCRIPT_PATH"
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot detect OS: /etc/os-release is missing."
    # shellcheck disable=SC1091
    source /etc/os-release
    case "${ID:-}" in
        debian|ubuntu) ;;
        *) die "Unsupported OS: ${ID:-unknown}. Supported: Debian and Ubuntu." ;;
    esac
    log_info "OS: ${PRETTY_NAME:-unknown}; architecture: $(uname -m)"
}

bootstrap_dependencies() {
    local packages=(curl jq openssl ca-certificates gnupg lsb-release iproute2 tar)
    local commands=(curl jq openssl update-ca-certificates gpg lsb_release ss tar)
    local missing=()
    local index
    for index in "${!commands[@]}"; do
        command -v "${commands[$index]}" >/dev/null 2>&1 || missing+=("${packages[$index]}")
    done
    if (( ${#missing[@]} > 0 )); then
        log_step "Installing bootstrap dependencies: ${missing[*]}"
        apt-get update -qq
        apt-get install -y -qq "${missing[@]}"
    fi
}

load_config() {
    if [[ -z "$DOMAIN" ]]; then
        read -r -p "$(printf '%bEnter Matrix domain: %b' "$C_BOLD" "$C_RESET")" DOMAIN
    fi
    DOMAIN="${DOMAIN,,}"
    [[ -n "$DOMAIN" ]] || die "DOMAIN is required."
    if [[ -z "$PUBLIC_IP" && -t 0 ]]; then
        read -r -p "$(printf '%bPublic IPv4 (blank for automatic detection): %b' "$C_BOLD" "$C_RESET")" PUBLIC_IP
    fi
}

validate_domain() {
    [[ ${#DOMAIN} -le 253 ]] || die "DOMAIN is longer than 253 characters."
    [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "Invalid DOMAIN: $DOMAIN"
    local label
    local IFS='.'
    read -r -a labels <<< "$DOMAIN"
    (( ${#labels[@]} >= 2 )) || die "DOMAIN must be a fully-qualified domain name."
    for label in "${labels[@]}"; do
        [[ -n "$label" && ${#label} -le 63 ]] || die "Invalid DNS label in DOMAIN: $DOMAIN"
        [[ "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Invalid DNS label: $label"
    done
}

validate_ipv4() {
    local ip="$1" octet
    local -a octets
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS='.' read -r -a octets <<< "$ip"
    (( ${#octets[@]} == 4 )) || return 1
    for octet in "${octets[@]}"; do
        [[ "$octet" =~ ^[0-9]+$ ]] || return 1
        (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
    done
}

detect_public_ip() {
    if [[ -z "$PUBLIC_IP" ]]; then
        log_step "Detecting public IPv4..."
        PUBLIC_IP=$(curl -4fsS --max-time 10 https://api.ipify.org 2>/dev/null) ||
            PUBLIC_IP=$(curl -4fsS --max-time 10 https://ifconfig.me 2>/dev/null) ||
            PUBLIC_IP=$(curl -4fsS --max-time 10 https://icanhazip.com 2>/dev/null) ||
            die "Cannot detect public IPv4. Set PUBLIC_IP explicitly."
    fi
    PUBLIC_IP="${PUBLIC_IP//$'\r'/}"
    PUBLIC_IP="${PUBLIC_IP//$'\n'/}"
    validate_ipv4 "$PUBLIC_IP" || die "Invalid PUBLIC_IP: $PUBLIC_IP"
    log_info "Public IPv4: $PUBLIC_IP"
}

ip_is_local() {
    ip -4 -o addr show 2>/dev/null |
        awk -v ip="$1" '{split($4, a, "/"); if (a[1] == ip) found=1} END {exit !found}'
}

# Coturn must bind to an address that exists on a local interface. On hosts with a
# directly assigned public address LOCAL_IP equals PUBLIC_IP; behind 1:1 NAT (many
# clouds) LOCAL_IP is the private address and the public one is advertised through
# --external-ip=PUBLIC/LOCAL.
detect_local_ip() {
    if [[ -z "$LOCAL_IP" ]]; then
        if ip_is_local "$PUBLIC_IP"; then
            LOCAL_IP="$PUBLIC_IP"
        else
            LOCAL_IP=$(ip -4 route get 1.1.1.1 2>/dev/null |
                awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}') || true
        fi
    fi
    LOCAL_IP="${LOCAL_IP//$'\r'/}"
    LOCAL_IP="${LOCAL_IP//$'\n'/}"
    [[ -n "$LOCAL_IP" ]] || die "Cannot detect the local IPv4 address. Set LOCAL_IP explicitly."
    validate_ipv4 "$LOCAL_IP" || die "Invalid LOCAL_IP: $LOCAL_IP"
    ip_is_local "$LOCAL_IP" || die "LOCAL_IP=$LOCAL_IP is not assigned to any local interface."
    if [[ "$LOCAL_IP" == "$PUBLIC_IP" ]]; then
        COTURN_EXTERNAL="$PUBLIC_IP"
        log_info "Coturn address: $LOCAL_IP (no NAT)"
    else
        COTURN_EXTERNAL="${PUBLIC_IP}/${LOCAL_IP}"
        log_info "Coturn address: local $LOCAL_IP, public $PUBLIC_IP (NAT)"
    fi
}

detect_ssh_port() {
    local port="" client_ip client_port server_ip
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client_ip client_port server_ip port <<< "$SSH_CONNECTION"
        : "$client_ip" "$client_port" "$server_ip"
    elif [[ -n "$SSH_PORT_CFG" ]]; then
        port="$SSH_PORT_CFG"
    else
        local -a ports=()
        mapfile -t ports < <(ss -H -ltnp 2>/dev/null | awk '/sshd/ {sub(/^.*:/,"",$4); print $4}' | sort -nu)
        if (( ${#ports[@]} == 1 )); then
            port="${ports[0]}"
        else
            die "Cannot unambiguously detect SSH port. Use an active SSH session or set SSH_PORT_CFG."
        fi
    fi
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        die "Invalid SSH port: $port"
    fi
    ss -H -ltnp 2>/dev/null | awk -v port=":${port}" '$4 ~ port "$" && $0 ~ /sshd/ {found=1} END {exit !found}' ||
        die "SSH port ${port} is not confirmed as an sshd listening socket."
    SSH_PORT="$port"
    log_info "Protected SSH port: $SSH_PORT"
}

check_dns() {
    if [[ "$SKIP_DNS_CHECK" == true ]]; then
        log_warn "DNS check explicitly skipped."
        return 0
    fi
    local -a dns_ips=()
    mapfile -t dns_ips < <(getent ahostsv4 "$DOMAIN" | awk '$2 == "STREAM" {print $1}' | sort -u)
    (( ${#dns_ips[@]} > 0 )) || die "No DNS A record found for $DOMAIN."
    local ip
    for ip in "${dns_ips[@]}"; do
        if [[ "$ip" == "$PUBLIC_IP" ]]; then
            log_info "DNS A record matches $PUBLIC_IP"
            return 0
        fi
    done
    die "DNS A records (${dns_ips[*]}) do not contain PUBLIC_IP=$PUBLIC_IP. Set SKIP_DNS_CHECK=true only for an intentional proxy/CDN setup."
}

existing_stack_running() {
    [[ -f "${WORKDIR}/docker-compose.yml" ]] || return 1
    command -v docker >/dev/null 2>&1 || return 1
    docker compose -f "${WORKDIR}/docker-compose.yml" ps -q 2>/dev/null |
        awk 'NF {found=1} END {exit !found}'
}

container_running() {
    [[ "$(docker inspect --format='{{.State.Running}}' "$1" 2>/dev/null || printf false)" == true ]]
}

socket_in_use() {
    local port="$1" protocol="$2"
    if [[ "$protocol" == tcp ]]; then
        ss -H -ltn "sport = :${port}" 2>/dev/null | awk 'NF {found=1} END {exit !found}'
    else
        ss -H -lun "sport = :${port}" 2>/dev/null | awk 'NF {found=1} END {exit !found}'
    fi
}

check_required_ports() {
    if existing_stack_running; then
        log_info "Existing compose stack is running; preserving its listeners during idempotent update."
        return 0
    fi
    log_step "Checking required ports..."
    local conflicts=0 port
    for port in 80 443 3478 5349 7881; do
        if socket_in_use "$port" tcp; then
            log_error "Port ${port}/tcp is occupied."
            conflicts=$((conflicts + 1))
        fi
    done
    if socket_in_use 3478 udp; then
        log_error "Port 3478/udp is occupied."
        conflicts=$((conflicts + 1))
    fi
    for port in $(seq 49160 49200) $(seq 50000 50100); do
        if socket_in_use "$port" udp; then
            log_error "Port ${port}/udp is occupied."
            conflicts=$((conflicts + 1))
        fi
    done
    (( conflicts == 0 )) || die "$conflicts required port(s) are occupied."
    log_info "Required ports are available."
}

configure_docker_repository() {
    # shellcheck disable=SC1091
    source /etc/os-release
    local repo_os="$ID" codename="${VERSION_CODENAME:-}"
    [[ "$repo_os" == debian || "$repo_os" == ubuntu ]] || die "Unsupported Docker repository OS: $repo_os"
    [[ -n "$codename" ]] || die "Cannot determine OS codename for Docker repository."
    local key_tmp
    key_tmp=$(mktemp)
    curl -fsSL "https://download.docker.com/linux/${repo_os}/gpg" -o "$key_tmp"
    install -m 0755 -d /etc/apt/keyrings
    gpg --dearmor --batch --yes -o /etc/apt/keyrings/docker.gpg "$key_tmp"
    rm -f "$key_tmp"
    chmod a+r /etc/apt/keyrings/docker.gpg
    local arch
    arch=$(dpkg --print-architecture)
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/%s %s stable\n' \
        "$arch" "$repo_os" "$codename" > /etc/apt/sources.list.d/docker.list
    chmod 0644 /etc/apt/sources.list.d/docker.list
}

install_docker() {
    if command -v docker >/dev/null 2>&1; then
        docker info >/dev/null 2>&1 || die "Docker CLI exists but daemon is unavailable; refusing automatic reinstall."
        if docker compose version >/dev/null 2>&1; then
            log_info "Docker Engine and Compose are operational."
            return 0
        fi
        log_step "Installing missing Docker Compose plugin..."
        configure_docker_repository
        apt-get update -qq
        apt-get install -y -qq docker-compose-plugin
    else
        log_step "Installing Docker Engine and Compose plugin..."
        configure_docker_repository
        apt-get update -qq
        apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
    fi
    docker info >/dev/null 2>&1 || die "Docker daemon is unavailable after installation."
    docker compose version >/dev/null 2>&1 || die "Docker Compose plugin is unavailable after installation."
    log_info "Docker: $(docker --version); $(docker compose version)"
}

backup_external_file() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    local destination
    destination="${RUN_DIR}/system$(dirname "$file")"
    mkdir -p "$destination"
    cp -a "$file" "${destination}/$(basename "$file")"
}

setup_swap() {
    log_step "Checking swap and swappiness..."
    local active=false
    if swapon --noheadings --show=NAME 2>/dev/null | awk 'NF {found=1} END {exit !found}'; then
        active=true
    elif [[ -f /swapfile ]]; then
        swapon /swapfile || die "Existing /swapfile cannot be activated."
        active=true
    fi
    local ram_mb
    ram_mb=$(awk '/MemTotal/ {printf "%d",$2/1024}' /proc/meminfo)
    if [[ "$active" == false && "$ram_mb" -lt 2048 ]]; then
        if [[ ! "$SWAP_SIZE_MB" =~ ^[0-9]+$ ]] || (( SWAP_SIZE_MB < 512 )); then
            die "Invalid SWAP_SIZE_MB=$SWAP_SIZE_MB"
        fi
        log_step "Creating ${SWAP_SIZE_MB} MB /swapfile..."
        fallocate -l "${SWAP_SIZE_MB}M" /swapfile 2>/dev/null ||
            dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_SIZE_MB" status=progress
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
        backup_external_file /etc/fstab
        if ! awk '$0 !~ /^[[:space:]]*#/ && $1 == "/swapfile" {found=1} END {exit !found}' /etc/fstab; then
            printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
        fi
    fi
    backup_external_file /etc/sysctl.d/99-matrix.conf
    local sysctl_tmp
    sysctl_tmp=$(mktemp)
    printf 'vm.swappiness=10\n' > "$sysctl_tmp"
    install -m 0644 "$sysctl_tmp" /etc/sysctl.d/99-matrix.conf
    rm -f "$sysctl_tmp"
    sysctl -w vm.swappiness=10 >/dev/null
}

ufw_rule_exists() {
    local rule="$1"
    ufw status 2>/dev/null | awk -v rule="$rule" '$1 == rule && $2 == "ALLOW" {found=1} END {exit !found}'
}

ensure_ufw_rule() {
    local rule="$1" comment="$2"
    if ufw_rule_exists "$rule"; then
        log_info "UFW rule already present: $rule"
        return 0
    fi
    ufw allow "$rule" comment "$comment" >/dev/null
    printf '%s\n' "$rule" >> "${RUN_DIR}/ufw-added.rules"
    log_info "Added UFW rule: $rule"
}

setup_ufw() {
    command -v ufw >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y -qq ufw; }
    cat <<RULES
Planned UFW additions:
  ${SSH_PORT}/tcp       SSH
  80/tcp, 443/tcp      Caddy
  3478/tcp, 3478/udp   Coturn
  5349/tcp             Coturn TLS
  49160:49200/udp      Coturn relay
  7881/tcp             LiveKit TCP
  50000:50100/udp      LiveKit RTC
RULES
    confirm "Apply these UFW rules?" || die "UFW changes declined."
    ensure_ufw_rule "${SSH_PORT}/tcp" "SSH"
    if ! ufw status 2>/dev/null | awk '$0 == "Status: active" {found=1} END {exit !found}'; then
        ufw --force enable
        log_info "UFW enabled after confirming SSH rule."
    fi
    ensure_ufw_rule 80/tcp HTTP
    ensure_ufw_rule 443/tcp HTTPS
    ensure_ufw_rule 3478/tcp "Coturn TCP"
    ensure_ufw_rule 3478/udp "Coturn UDP"
    ensure_ufw_rule 5349/tcp "Coturn TLS"
    ensure_ufw_rule 49160:49200/udp "Coturn relay"
    ensure_ufw_rule 7881/tcp "LiveKit TCP"
    ensure_ufw_rule 50000:50100/udp "LiveKit RTC"
}

load_saved_secrets() {
    local file="${1:-$WORKDIR}/.secrets.env" key value
    local -A seen=()
    [[ -f "$file" ]] || return 0
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
        [[ -n "$key" ]] || continue
        case "$key" in
            POSTGRES_PASSWORD|TURN_SECRET|LIVEKIT_SECRET|REGISTRATION_SHARED_SECRET|MACAROON_SECRET_KEY|FORM_SECRET)
                [[ -n "$value" && ! -v "seen[$key]" ]] || die "Empty or duplicate $key in .secrets.env."
                seen[$key]=1
                if [[ -n "${!key:-}" && "${!key}" != "$value" ]]; then
                    die "$key differs from the saved value; implicit secret rotation is forbidden."
                fi
                printf -v "$key" '%s' "$value"
                ;;
            *) die "Unexpected key in .secrets.env: $key" ;;
        esac
    done < "$file"
    for key in POSTGRES_PASSWORD TURN_SECRET LIVEKIT_SECRET REGISTRATION_SHARED_SECRET MACAROON_SECRET_KEY FORM_SECRET; do
        [[ -v "seen[$key]" ]] || die "Missing $key in .secrets.env. Restore the original secrets before continuing."
    done
    log_info "Existing secrets loaded."
}

gen_secret() {
    openssl rand -hex "${1:-16}"
}

prepare_secrets() {
    local existing_hs="${WORKDIR}/synapse/data/homeserver.yaml"
    if [[ ! -s "$WORKDIR/.secrets.env" && ( -f "$existing_hs" || -f "$WORKDIR/postgres/PG_VERSION" || -f "$WORKDIR/docker-compose.yml" ) ]]; then
        die "Existing Synapse configuration found without .secrets.env; refusing to regenerate secrets."
    fi
    load_saved_secrets
    : "${POSTGRES_PASSWORD:=$(gen_secret 16)}"
    : "${TURN_SECRET:=$(gen_secret 16)}"
    : "${LIVEKIT_SECRET:=$(gen_secret 16)}"
    : "${REGISTRATION_SHARED_SECRET:=$(gen_secret 32)}"
    : "${MACAROON_SECRET_KEY:=$(gen_secret 32)}"
    : "${FORM_SECRET:=$(gen_secret 32)}"
}

# Prints the server_name from an existing homeserver.yaml (nothing if absent).
read_server_name() {
    local file="${1:-$WORKDIR}/synapse/data/homeserver.yaml" value
    [[ -f "$file" ]] || return 0
    value=$(awk '$1 == "server_name:" {print $2; exit}' "$file")
    value="${value#\"}"
    value="${value%\"}"
    value="${value#\'}"
    value="${value%\'}"
    printf '%s\n' "$value"
}

check_server_name() {
    local file="${WORKDIR}/synapse/data/homeserver.yaml" existing
    [[ -f "$file" ]] || return 0
    existing=$(read_server_name)
    [[ -n "$existing" ]] || die "Cannot read existing Synapse server_name."
    [[ "$existing" == "$DOMAIN" ]] || die "Refusing to change server_name from $existing to $DOMAIN."
}

backup_config_file() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    local relative="${file#"${WORKDIR}"/}"
    local destination="${RUN_DIR}/config-backups/${relative}"
    mkdir -p "$(dirname "$destination")"
    cp -a "$file" "$destination"
}

queue_recreate() {
    local service="$1" queued
    for queued in ${RECREATE_SERVICES[@]+"${RECREATE_SERVICES[@]}"}; do
        if [[ "$queued" == "$service" ]]; then
            return 0
        fi
    done
    RECREATE_SERVICES+=("$service")
}

# commit_file TEMP DEST MODE [SERVICE]
# Replaces DEST atomically. When an already existing file changes and SERVICE is
# given, the service is queued for recreation: file bind mounts keep pointing at
# the old inode after mv, so the container would otherwise keep the old config.
commit_file() {
    local temporary="$1" destination="$2" mode="$3" service="${4:-}"
    if [[ -n "$service" && -e "$STATE_DIR/recreate.$service" ]]; then
        queue_recreate "$service"
    fi
    if [[ -f "$destination" ]] && cmp -s "$temporary" "$destination"; then
        rm -f "$temporary"
        log_info "Unchanged: ${destination#"${WORKDIR}"/}"
        return 0
    fi
    backup_config_file "$destination"
    chmod "$mode" "$temporary"
    # Persist the action before mv so an interrupted update can be retried.
    if [[ -n "$service" && -f "$destination" ]]; then
        touch "$STATE_DIR/recreate.$service"
        queue_recreate "$service"
    fi
    mv -f "$temporary" "$destination"
    log_info "Updated: ${destination#"${WORKDIR}"/}"
}

render_configs() {
    log_step "Rendering configuration atomically..."
    mkdir -p "${WORKDIR}"/{postgres,synapse/data,caddy/data,caddy/config,livekit,coturn/certs}
    chmod 755 \
        "${WORKDIR}/caddy" \
        "${WORKDIR}/caddy/data" \
        "${WORKDIR}/caddy/config" \
        "${WORKDIR}/coturn" \
        "${WORKDIR}/coturn/certs"
    local tmp

    tmp=$(mktemp "${WORKDIR}/docker-compose.yml.tmp.XXXXXX")
    cat > "$tmp" <<COMPOSE
services:
  postgres:
    image: postgres:${POSTGRES_VERSION}
    container_name: postgres
    restart: unless-stopped
    environment:
      POSTGRES_DB: synapse
      POSTGRES_USER: synapse
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_INITDB_ARGS: "--encoding=UTF8 --locale=C"
    volumes:
      - ./postgres:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U synapse -d synapse"]
      interval: 5s
      timeout: 3s
      retries: 20

  synapse:
    image: ghcr.io/element-hq/synapse:${SYNAPSE_VERSION}
    container_name: synapse
    restart: unless-stopped
    environment:
      UID: "0"
      GID: "0"
    depends_on:
      postgres:
        condition: service_healthy
    volumes:
      - ./synapse/data:/data
    expose:
      - "8008"

  coturn:
    image: coturn/coturn:${COTURN_VERSION}
    container_name: coturn
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./coturn/certs:/certs:ro
    command:
      - -l
      - stdout
      - --use-auth-secret
      - --static-auth-secret=${TURN_SECRET}
      - --realm=${DOMAIN}
      - --server-name=${DOMAIN}
      - --listening-ip=${LOCAL_IP}
      - --relay-ip=${LOCAL_IP}
      - --external-ip=${COTURN_EXTERNAL}
      - --listening-port=3478
      - --tls-listening-port=5349
      - --cert=/certs/${DOMAIN}.crt
      - --pkey=/certs/${DOMAIN}.key
      - --min-port=49160
      - --max-port=49200
      - --fingerprint
      - --no-tlsv1
      - --no-cli
      - --no-multicast-peers
      - --denied-peer-ip=0.0.0.0-0.255.255.255
      - --denied-peer-ip=10.0.0.0-10.255.255.255
      - --denied-peer-ip=100.64.0.0-100.127.255.255
      - --denied-peer-ip=127.0.0.0-127.255.255.255
      - --denied-peer-ip=169.254.0.0-169.254.255.255
      - --denied-peer-ip=172.16.0.0-172.31.255.255
      - --denied-peer-ip=192.0.0.0-192.0.0.255
      - --denied-peer-ip=192.168.0.0-192.168.255.255
      - --denied-peer-ip=198.18.0.0-198.19.255.255

  livekit:
    image: livekit/livekit-server:${LIVEKIT_VERSION}
    container_name: livekit
    restart: unless-stopped
    command: ["--config", "/livekit.yaml"]
    volumes:
      - ./livekit/livekit.yaml:/livekit.yaml:ro
    expose:
      - "7880"
    ports:
      - "7881:7881/tcp"
      - "50000-50100:50000-50100/udp"

  lk-jwt-service:
    image: ghcr.io/element-hq/lk-jwt-service:${LK_JWT_VERSION}
    container_name: lk-jwt-service
    restart: unless-stopped
    env_file:
      - ./livekit/.env
    expose:
      - "8080"

  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: caddy
    restart: unless-stopped
    depends_on:
      - synapse
      - livekit
      - lk-jwt-service
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./caddy/Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy/data:/data
      - ./caddy/config:/config
COMPOSE
    commit_file "$tmp" "${WORKDIR}/docker-compose.yml" 0600

    tmp=$(mktemp "${WORKDIR}/synapse/data/homeserver.yaml.tmp.XXXXXX")
    cat > "$tmp" <<HOMESERVER
server_name: "${DOMAIN}"
public_baseurl: "https://${DOMAIN}/"
pid_file: /data/homeserver.pid
listeners:
  - port: 8008
    type: http
    tls: false
    x_forwarded: true
    resources:
      - names: [client, federation]
        compress: false
database:
  name: psycopg2
  args:
    user: synapse
    password: "${POSTGRES_PASSWORD}"
    database: synapse
    host: postgres
    port: 5432
    cp_min: 5
    cp_max: 10
media_store_path: /data/media_store
registration_shared_secret: "${REGISTRATION_SHARED_SECRET}"
report_stats: false
macaroon_secret_key: "${MACAROON_SECRET_KEY}"
form_secret: "${FORM_SECRET}"
signing_key_path: "/data/${DOMAIN}.signing.key"
trusted_key_servers:
  - server_name: "matrix.org"
turn_uris:
  - "turn:${DOMAIN}:3478?transport=udp"
  - "turn:${DOMAIN}:3478?transport=tcp"
  - "turns:${DOMAIN}:5349?transport=tcp"
turn_shared_secret: "${TURN_SECRET}"
turn_user_lifetime: 86400000
turn_allow_guests: false
experimental_features:
  msc3266_enabled: true
  msc4222_enabled: true
max_event_delay_duration: 24h
rc_message:
  per_second: 0.5
  burst_count: 30
rc_delayed_event_mgmt:
  per_second: 1
  burst_count: 20
HOMESERVER
    commit_file "$tmp" "${WORKDIR}/synapse/data/homeserver.yaml" 0600 synapse

    tmp=$(mktemp "${WORKDIR}/caddy/Caddyfile.tmp.XXXXXX")
    cat > "$tmp" <<CADDY
${DOMAIN} {
    handle /.well-known/matrix/server {
        header Content-Type application/json
        respond \`{"m.server":"${DOMAIN}:443"}\` 200
    }
    handle /.well-known/matrix/client {
        header Content-Type application/json
        header Access-Control-Allow-Origin "*"
        header Access-Control-Allow-Methods "GET, POST, PUT, DELETE, OPTIONS"
        header Access-Control-Allow-Headers "X-Requested-With, Content-Type, Authorization"
        respond \`{"m.homeserver":{"base_url":"https://${DOMAIN}"},"org.matrix.msc4143.rtc_foci":[{"type":"livekit","livekit_service_url":"https://${DOMAIN}/livekit/jwt"}]}\` 200
    }
    handle /livekit/jwt/* {
        uri strip_prefix /livekit/jwt
        reverse_proxy lk-jwt-service:8080
    }
    handle /livekit/sfu/* {
        uri strip_prefix /livekit/sfu
        reverse_proxy livekit:7880
    }
    encode gzip
    reverse_proxy synapse:8008
}
CADDY
    commit_file "$tmp" "${WORKDIR}/caddy/Caddyfile" 0644 caddy

    tmp=$(mktemp "${WORKDIR}/livekit/livekit.yaml.tmp.XXXXXX")
    cat > "$tmp" <<LIVEKIT
port: 7880
bind_addresses: ["0.0.0.0"]
rtc:
  tcp_port: 7881
  port_range_start: 50000
  port_range_end: 50100
  use_external_ip: true
room:
  auto_create: false
keys:
  matrixrtc: ${LIVEKIT_SECRET}
webhook:
  api_key: matrixrtc
  urls:
    - https://${DOMAIN}/livekit/jwt/sfu_webhook
LIVEKIT
    commit_file "$tmp" "${WORKDIR}/livekit/livekit.yaml" 0600 livekit

    tmp=$(mktemp "${WORKDIR}/livekit/.env.tmp.XXXXXX")
    cat > "$tmp" <<LIVEKITENV
LIVEKIT_KEY=matrixrtc
LIVEKIT_SECRET=${LIVEKIT_SECRET}
LIVEKIT_URL=wss://${DOMAIN}/livekit/sfu
LIVEKIT_FULL_ACCESS_HOMESERVERS=${DOMAIN}
LIVEKITENV
    commit_file "$tmp" "${WORKDIR}/livekit/.env" 0600 lk-jwt-service

    tmp=$(mktemp "${WORKDIR}/.secrets.env.tmp.XXXXXX")
    cat > "$tmp" <<SECRETS
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
TURN_SECRET=${TURN_SECRET}
LIVEKIT_SECRET=${LIVEKIT_SECRET}
REGISTRATION_SHARED_SECRET=${REGISTRATION_SHARED_SECRET}
MACAROON_SECRET_KEY=${MACAROON_SECRET_KEY}
FORM_SECRET=${FORM_SECRET}
SECRETS
    commit_file "$tmp" "${WORKDIR}/.secrets.env" 0600

    docker compose -f "${WORKDIR}/docker-compose.yml" config --quiet || die "Rendered docker-compose.yml is invalid."
}

wait_for_postgres() {
    local waited=0
    until docker compose -f "${WORKDIR}/docker-compose.yml" exec -T postgres pg_isready -h 127.0.0.1 -U synapse -d synapse >/dev/null 2>&1; do
        (( waited >= 60 )) && die "PostgreSQL did not become ready within 60 seconds."
        sleep 2
        waited=$((waited + 2))
    done
}

wait_for_synapse() {
    local waited=0
    while true; do
        if docker compose -f "${WORKDIR}/docker-compose.yml" exec -T synapse \
            python - <<'PY' >/dev/null 2>&1
import urllib.request
urllib.request.urlopen("http://127.0.0.1:8008/_matrix/client/versions", timeout=5)
PY
        then
            log_info "Synapse is ready."
            return 0
        fi
        (( waited >= 180 )) && die "Synapse did not become ready within 180 seconds."
        sleep 3
        waited=$((waited + 3))
    done
}

# Prints the newest Caddy certificate for the domain. Caddy keeps certificates of
# every issuer it has used, so "first match" could be a stale one.
find_caddy_certificate() {
    local target_domain="${1:-$DOMAIN}"
    find "${WORKDIR}/caddy/data" -type f -name "${target_domain}.crt" -path "*/${target_domain}/*" \
        -printf '%T@ %p\n' 2>/dev/null |
        sort -nr |
        awk 'NR == 1 {sub(/^[^ ]+ /, ""); print}' || true
}

# Use the image selected by the node, including on a fresh restore.
coturn_image() {
    local image
    image=$(awk '$1=="image:" && $2 ~ /^coturn\/coturn:/ {print $2; exit}' "${1:-$WORKDIR}/docker-compose.yml")
    printf '%s\n' "${image:-coturn/coturn:${COTURN_VERSION}}"
}

# Prints "uid:gid" of the user the Coturn image runs as.
coturn_runtime_owner() {
    local output uid gid image
    image=$(coturn_image "${1:-$WORKDIR}") || return 1
    if [[ "$(docker inspect --format='{{.Config.Image}}' coturn 2>/dev/null)" == "$image" ]] &&
       output=$(docker exec coturn id 2>/dev/null); then
        :
    else
        output=$(docker run --rm --network none --entrypoint id "$image" 2>/dev/null) || return 1
    fi
    [[ "$output" =~ uid=([0-9]+) ]] || return 1
    uid="${BASH_REMATCH[1]}"
    [[ "$output" =~ gid=([0-9]+) ]] || return 1
    gid="${BASH_REMATCH[1]}"
    printf '%s:%s\n' "$uid" "$gid"
}

# Applies ownership and modes: the key is readable only by the user Coturn runs as.
set_coturn_cert_perms() {
    local cert="$1" key="$2" root="${3:-$WORKDIR}" owner
    chmod 0400 "$key"
    owner=$(coturn_runtime_owner "$root") || die "Cannot determine Coturn UID/GID. Private key kept at mode 0400."
    chown "$owner" "$key"
    chmod 755 "$root/coturn" "$root/coturn/certs"
    chmod 644 "$cert"
}

# Returns non-zero (without exiting) if the pair is unusable.
validate_tls_pair() {
    local cert="$1" key="$2" cert_public key_public
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1 || {
        log_error "Certificate is invalid or expires within 24 hours."
        return 1
    }
    # Check the DNS identity locally. This is not a public CA trust check.
    openssl verify -partial_chain -trusted "$cert" -verify_hostname "$DOMAIN" "$cert" >/dev/null 2>&1 || {
        log_error "Certificate is not valid for $DOMAIN."
        return 1
    }
    openssl pkey -in "$key" -passin pass: -noout >/dev/null 2>&1 || {
        log_error "Private key is invalid."
        return 1
    }
    cert_public=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | openssl sha256) || return 1
    key_public=$(openssl pkey -in "$key" -pubout -outform DER | openssl sha256) || return 1
    [[ "$cert_public" == "$key_public" ]] || {
        log_error "Certificate and private key do not match."
        return 1
    }
}

# Validate both files before replacing either. Keep a pending restart across runs.
copy_coturn_certificate() {
    local cert_src key_src cert_dst key_dst tmp_cert tmp_key san
    cert_src=$(find_caddy_certificate)
    key_src="${cert_src%.crt}.key"
    cert_dst="${WORKDIR}/coturn/certs/${DOMAIN}.crt"
    key_dst="${WORKDIR}/coturn/certs/${DOMAIN}.key"
    mkdir -p "${WORKDIR}/coturn/certs"
    tmp_cert=$(mktemp "${WORKDIR}/coturn/certs/.${DOMAIN}.crt.tmp.XXXXXX")
    CLEANUP_PATHS+=("$tmp_cert")
    tmp_key=$(mktemp "${WORKDIR}/coturn/certs/.${DOMAIN}.key.tmp.XXXXXX")
    CLEANUP_PATHS+=("$tmp_key")
    if [[ -n "$cert_src" && -f "$cert_src" && -f "$key_src" ]]; then
        cp -- "$cert_src" "$tmp_cert"
        cp -- "$key_src" "$tmp_key"
    elif [[ "$COTURN_SELF_SIGNED" == true ]]; then
        log_warn "Generating explicitly requested self-signed Coturn certificate."
        san="DNS:${DOMAIN}"
        if [[ -n "$PUBLIC_IP" ]]; then
            san="${san},IP:${PUBLIC_IP}"
        fi
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -days 30 -keyout "$tmp_key" -out "$tmp_cert" \
            -subj "/CN=${DOMAIN}" -addext "subjectAltName=${san}" >/dev/null 2>&1
    else
        rm -f "$tmp_cert" "$tmp_key"
        die "Caddy certificate not found; refusing implicit self-signed fallback."
    fi
    if ! validate_tls_pair "$tmp_cert" "$tmp_key"; then
        rm -f "$tmp_cert" "$tmp_key"
        die "Refusing to install an invalid Coturn certificate pair; the existing files were left untouched."
    fi
    if [[ -f "$cert_dst" && -f "$key_dst" ]] && cmp -s "$tmp_cert" "$cert_dst" && cmp -s "$tmp_key" "$key_dst"; then
        rm -f "$tmp_cert" "$tmp_key"
        set_coturn_cert_perms "$cert_dst" "$key_dst"
        log_info "Coturn certificate is already up to date."
        return 0
    fi
    # A timer run needs a backup directory only when replacing files.
    if [[ "${1:-}" == sync ]]; then
        init_run
    fi
    set_coturn_cert_perms "$tmp_cert" "$tmp_key"
    backup_config_file "$cert_dst"
    backup_config_file "$key_dst"
    touch "$STATE_DIR/coturn.restart"
    mv -fT "$tmp_cert" "$cert_dst"
    if ! mv -fT "$tmp_key" "$key_dst"; then
        local previous="$RUN_DIR/config-backups/coturn/certs/$DOMAIN.crt"
        if [[ -f "$previous" ]]; then
            cp -a -- "$previous" "$cert_dst"
        else
            rm -f -- "$cert_dst"
        fi
        die "Cannot install the Coturn key. Certificate replacement rolled back."
    fi
    log_info "Coturn certificate installed."
}

coturn_serves_certificate() {
    local ip="$1" domain="$2" expected served
    expected=$(openssl x509 -in "$WORKDIR/coturn/certs/$domain.crt" -noout -fingerprint -sha256) || return 1
    served=$(timeout 5 openssl s_client -connect "$ip:5349" -servername "$domain" </dev/null 2>/dev/null |
        openssl x509 -noout -fingerprint -sha256 2>/dev/null) || return 1
    [[ -n "$expected" && "$served" == "$expected" ]]
}

finish_coturn_sync() {
    local was_running="$1" ip attempt
    [[ -e "$STATE_DIR/coturn.restart" ]] || return 0
    if [[ "$was_running" == true ]]; then
        docker compose -f "$WORKDIR/docker-compose.yml" restart coturn || die "Coturn restart failed. Retry sync-certs."
    fi
    ip=$(awk -F= '/--listening-ip=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$WORKDIR/docker-compose.yml")
    validate_ipv4 "$ip" || die "Cannot verify Coturn listening IP."
    for attempt in {1..10}; do
        if coturn_serves_certificate "$ip" "$DOMAIN"; then
            rm -f -- "$STATE_DIR/coturn.restart"
            log_info "Coturn serves the expected certificate on TCP 5349."
            return 0
        fi
        sleep 1
    done
    die "Cannot confirm the active Coturn certificate. Check the service and retry sync-certs."
}

setup_coturn_cert_sync_timer() {
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
        log_warn "systemd is not active; skipping automatic Coturn certificate sync timer."
        return 0
    fi

    local svc="/etc/systemd/system/matrix-coturn-cert-sync.service"
    local tmr="/etc/systemd/system/matrix-coturn-cert-sync.timer"
    local tmp

    backup_external_file "$svc"
    backup_external_file "$tmr"

    tmp=$(mktemp)
    cat > "$tmp" <<UNIT
[Unit]
Description=Sync Caddy TLS certificate to Coturn
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "${SCRIPT_PATH}" sync-certs
UNIT
    install -m 0644 "$tmp" "$svc"
    rm -f "$tmp"

    tmp=$(mktemp)
    cat > "$tmp" <<UNIT
[Unit]
Description=Daily check for Caddy -> Coturn TLS certificate sync

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    install -m 0644 "$tmp" "$tmr"
    rm -f "$tmp"

    systemctl daemon-reload
    systemctl enable --now matrix-coturn-cert-sync.timer >/dev/null
    log_info "Enabled systemd timer: matrix-coturn-cert-sync.timer (script: ${SCRIPT_PATH})"
}

mode_enable_timer() {
    check_root
    acquire_lock die
    init_run
    setup_coturn_cert_sync_timer
}

mode_sync_certs() {
    check_root
    if ! acquire_lock skip; then
        log_warn "Another run is in progress; skipping certificate sync."
        return 0
    fi
    [[ -f "${WORKDIR}/docker-compose.yml" ]] || die "docker-compose.yml not found. Run install first."

    if [[ -z "$DOMAIN" ]]; then
        DOMAIN=$(read_server_name)
    fi
    [[ -n "$DOMAIN" ]] || die "Cannot determine Matrix domain."

    validate_domain
    check_server_name
    # The timer must never generate a self-signed replacement.
    local COTURN_SELF_SIGNED=false
    copy_coturn_certificate sync
    finish_coturn_sync true
}

generate_signing_key() {
    local key_path="${WORKDIR}/synapse/data/${DOMAIN}.signing.key"
    if [[ -s "$key_path" ]]; then
        return 0
    fi
    [[ ! -s "$WORKDIR/postgres/PG_VERSION" ]] || die "Existing database has no usable signing key. Restore the original key."
    log_step "Generating Synapse signing key..."
    local tmp
    tmp=$(mktemp "${WORKDIR}/synapse/data/.signing.key.tmp.XXXXXX")
    if ! docker run --rm --entrypoint="" \
        -v "${WORKDIR}/synapse/data:/data" \
        "ghcr.io/element-hq/synapse:${SYNAPSE_VERSION}" \
        python -m synapse._scripts.generate_signing_key -o "/data/$(basename "$tmp")" \
        >/dev/null 2>&1; then
        rm -f "$tmp"
        die "Failed to generate Synapse signing key."
    fi
    chmod 0600 "$tmp"
    mv -f "$tmp" "$key_path"
    log_info "Signing key created: ${key_path#"${WORKDIR}"/}"
}

start_stack() {
    cd "$WORKDIR"
    generate_signing_key
    docker compose up -d postgres synapse livekit lk-jwt-service caddy
    if (( ${#RECREATE_SERVICES[@]} > 0 )); then
        log_step "Recreating services with changed configuration: ${RECREATE_SERVICES[*]}"
        docker compose up -d --force-recreate --no-deps "${RECREATE_SERVICES[@]}"
        local service
        for service in "${RECREATE_SERVICES[@]}"; do
            rm -f -- "$STATE_DIR/recreate.$service"
        done
    fi
    wait_for_postgres
    wait_for_synapse
    local waited=0 coturn_was_running=false
    while [[ -z "$(find_caddy_certificate)" ]]; do
        (( waited >= 125 )) && break
        [[ "$(docker inspect --format='{{.State.Running}}' caddy 2>/dev/null)" == true ]] || die "Caddy stopped before obtaining a certificate."
        sleep 2
        waited=$((waited + 2))
    done
    if container_running coturn; then
        coturn_was_running=true
    fi
    copy_coturn_certificate
    docker compose up -d coturn
    finish_coturn_sync "$coturn_was_running"
    log_info "Stack started."
}

# A full archive must include the node identity and the generated configuration.
require_node_files() {
    local root="$1" domain="$2" item
    local -a tls=("coturn/certs/$domain.crt" "coturn/certs/$domain.key")
    if [[ "${3:-}" == recovery ]]; then
        tls=()
    fi
    local POSTGRES_PASSWORD TURN_SECRET LIVEKIT_SECRET REGISTRATION_SHARED_SECRET MACAROON_SECRET_KEY FORM_SECRET
    [[ -n "$domain" ]] || die "Cannot determine server_name from homeserver.yaml."
    for item in docker-compose.yml .secrets.env synapse/data/homeserver.yaml \
        "synapse/data/$domain.signing.key" caddy/Caddyfile livekit/livekit.yaml livekit/.env \
        "${tls[@]}"; do
        [[ -s "$root/$item" && -f "$root/$item" ]] || die "Missing or empty node file: $item"
    done
    load_saved_secrets "$root"
    [[ "$(awk '$1=="POSTGRES_PASSWORD:" {print $2; exit}' "$root/docker-compose.yml")" == "$POSTGRES_PASSWORD" &&
       "$(awk '$1=="password:" {print $2; exit}' "$root/synapse/data/homeserver.yaml")" == "\"$POSTGRES_PASSWORD\"" ]] ||
        die "PostgreSQL credentials disagree across node configuration files."
}

validate_archive_entries() {
    # A backup from this installer contains only regular files and directories.
    tar -tvzf "$1" | awk 'substr($0,1,1) !~ /^[-d]$/ {bad=1} END {exit bad}' &&
        tar -tzf "$1" | awk '/(^\/|(^|\/)\.\.(\/|$))/ {bad=1} END {exit bad}' ||
        die "Corrupt archive or unsupported links, paths or special files."
}

# Explicit status checks are essential inside $(...) and when called in an OR list.
# Keep the unfinished archive out of latest_backup and publish in one rename.
create_backup() (
    local mode="${1:-manual}" prefix=matrix_backup database_dump=no
    local stamp archive stage item manifest_domain
    local -a items=()
    [[ -f "$WORKDIR/docker-compose.yml" ]] || die "docker-compose.yml not found; nothing to back up."
    mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || die "Cannot prepare backup directory."
    staging_root=$(mktemp -d "$BACKUP_DIR/.stage.XXXXXX") || die "Cannot create backup staging directory."
    trap 'rm -rf -- "$staging_root"' EXIT
    stage="$staging_root/data"
    mkdir -m 700 "$stage" || die "Cannot create backup staging area."
    if [[ "$mode" == initial ]]; then
        # Only allowed by prepare_update_backup before PGDATA has been initialized.
        prefix=matrix_recovery
    elif [[ -d "$WORKDIR/postgres" ]] && container_running postgres; then
        docker compose -f "$WORKDIR/docker-compose.yml" exec -T postgres \
            pg_dump -U synapse -d synapse -Fc </dev/null > "$stage/postgres.dump" || die "pg_dump failed."
        [[ -s "$stage/postgres.dump" ]] || die "pg_dump produced an empty dump."
        docker compose -f "$WORKDIR/docker-compose.yml" exec -T postgres \
            pg_restore --file=/dev/null < "$stage/postgres.dump" || die "Database dump failed validation."
        database_dump=yes
    elif [[ "$mode" == manual && "$ALLOW_FILE_ONLY_BACKUP" == true ]]; then
        prefix=matrix_files
        log_warn "Files only. This archive has no database and cannot be used with restore."
    else
        die "A full backup requires the running PostgreSQL service and its data directory."
    fi
    for item in docker-compose.yml caddy synapse livekit coturn .secrets.env; do
        [[ -e "$WORKDIR/$item" ]] && items+=("$item")
    done
    tar -C "$WORKDIR" -cf - "${items[@]}" | tar -C "$stage" -xf - || die "Failed to stage node files."
    manifest_domain=$(read_server_name "$stage") || die "Cannot read server_name."
    if [[ "$database_dump" == yes ]]; then
        if [[ "$mode" == update && ( ! -s "$stage/coturn/certs/$manifest_domain.crt" ||
                                      ! -s "$stage/coturn/certs/$manifest_domain.key" ) ]]; then
            prefix=matrix_recovery
            require_node_files "$stage" "$manifest_domain" recovery
        else
            require_node_files "$stage" "$manifest_domain"
        fi
    fi
    if [[ "$prefix" == matrix_recovery ]]; then
        log_warn "Incomplete installation. Manual recovery archive only (database_dump=$database_dump)."
    fi
    stamp=$(date -u '+%Y%m%dT%H%M%SZ_%N') || die "Cannot timestamp backup."
    archive="$BACKUP_DIR/${prefix}_$stamp.tar.gz"
    printf 'format=matrix-node-v1\ncreated_utc=%s\ndomain=%s\ndatabase_dump=%s\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${manifest_domain:-unknown}" "$database_dump" \
        > "$stage/BACKUP_MANIFEST" || die "Failed to write backup manifest."
    tar -C "$stage" -czf "$staging_root/archive" . || die "Failed to package backup."
    chmod 600 "$staging_root/archive" || die "Cannot protect backup."
    validate_archive_entries "$staging_root/archive"
    mv -T -- "$staging_root/archive" "$archive" || die "Cannot publish backup."
    printf '%s\n' "$archive"
)

prepare_update_backup() {
    local data="$WORKDIR/postgres" mode=update archive first
    if [[ -s "$data/PG_VERSION" ]]; then
        if ! container_running postgres; then
            log_info "Starting the existing PostgreSQL service for the safety backup."
            docker compose -f "$WORKDIR/docker-compose.yml" up -d --no-deps --no-recreate postgres
        fi
        wait_for_postgres
    elif [[ -d "$data" ]] && first=$(find "$data" -mindepth 1 -maxdepth 1 -print -quit) &&
         [[ -z "$first" ]] && docker info >/dev/null 2>&1 && ! container_running postgres; then
        mode=initial
    else
        die "Missing PG_VERSION and cannot confirm an empty PostgreSQL directory. Refusing update."
    fi
    archive=$(create_backup "$mode") || die "Update cancelled: safety backup failed."
    log_info "Pre-update backup saved to: $archive"
}

latest_backup() {
    find "$BACKUP_DIR" -maxdepth 1 -type f -name 'matrix_backup_*.tar.gz' -printf '%T@ %p\n' 2>/dev/null |
        sort -nr | awk 'NR == 1 {sub(/^[^ ]+ /, ""); print}'
}

# Feed the password via stdin, using the TCP path rather than local socket trust.
verify_postgres_login() {
    printf '%s\n' "$POSTGRES_PASSWORD" | docker compose -f "$WORKDIR/docker-compose.yml" \
        exec -T postgres sh -ec '
            IFS= read -r PGPASSWORD
            export PGPASSWORD PGCONNECT_TIMEOUT=5
            exec psql -X -w -h postgres -U synapse -d synapse -c "SELECT 1"
        ' >/dev/null || die "PostgreSQL login with the backed-up credentials failed."
}

# Load into a clean database before interrupting Synapse. Use unique names and
# never remove a database left by an earlier restore. Both renames commit together.
restore_postgres_database() {
    local dump="$1" existing="$2" log="$RUN_DIR/pg_restore.log"
    local suffix="${RUN_ID,,}" target previous
    suffix="${suffix//./_}"
    [[ "$suffix" =~ ^[a-z0-9_]{1,40}$ ]] || die "Invalid restore identifier."
    target="synapse_restore_$suffix"
    previous="synapse_previous_$suffix"
    local -a compose=(docker compose -f "$WORKDIR/docker-compose.yml")
    local -a psql=("${compose[@]}" exec -T postgres psql -X -v ON_ERROR_STOP=1 -U synapse -d postgres)
    "${psql[@]}" -c "CREATE DATABASE $target OWNER synapse TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C'" \
        >"$log" 2>&1 || die "Cannot create $target. See $log."
    if ! "${compose[@]}" exec -T postgres pg_restore -U synapse -d "$target" \
        --single-transaction --exit-on-error < "$dump" >>"$log" 2>&1; then
        "${psql[@]}" -c "DROP DATABASE $target" >>"$log" 2>&1 || log_warn "Inspect staging database $target."
        die "Database restore failed before switching databases. See $log."
    fi
    if [[ "$existing" == true ]]; then
        "${compose[@]}" stop synapse caddy livekit lk-jwt-service coturn
    fi
    # Refuse the switch if any other clients remain connected.
    if ! "${psql[@]}" >>"$log" 2>&1 <<SQL
BEGIN;
ALTER DATABASE synapse RENAME TO $previous;
ALTER DATABASE $target RENAME TO synapse;
COMMIT;
SQL
    then
        die "Database switch was not confirmed. Inspect synapse, $target, $previous and $log before retrying."
    fi
    if [[ "$existing" == true ]]; then
        log_warn "Previous database retained as $previous. Remove manually only after verifying recovery."
    else
        # This is the empty database created by the PostgreSQL entrypoint.
        "${psql[@]}" -c "DROP DATABASE $previous" >>"$log" 2>&1 || log_warn "Empty database retained as $previous."
    fi
}

restore_backup() {
    local archive="${1:-}" stage manifest item existing=false pre_restore_bak image
    local -a compose=(docker compose -f "$WORKDIR/docker-compose.yml")
    [[ -n "$archive" ]] || archive=$(latest_backup)
    [[ -n "$archive" ]] || die "No backup archive found."
    archive=$(readlink -f -- "$archive")
    [[ -f "$archive" && "${archive%/*}" == "$BACKUP_DIR" && "${archive##*/}" == matrix_backup_*.tar.gz ]] ||
        die "Restore requires a trusted full archive in $BACKUP_DIR."
    validate_archive_entries "$archive"
    stage=$(mktemp -d "$BACKUP_DIR/.stage.XXXXXX")
    CLEANUP_PATHS+=("$stage")
    tar -xzf "$archive" -C "$stage" || die "Archive extraction failed."
    manifest="$stage/BACKUP_MANIFEST"
    grep -Fxq 'format=matrix-node-v1' "$manifest" || die "Unsupported backup format."
    grep -Fxq 'database_dump=yes' "$manifest" && [[ -s "$stage/postgres.dump" ]] ||
        die "Full restore requires a database dump."
    local saved_domain
    saved_domain=$(read_server_name "$stage")
    [[ -z "$DOMAIN" || "$DOMAIN" == "$saved_domain" ]] || die "Backup domain differs from DOMAIN."
    DOMAIN="$saved_domain"
    validate_domain
    check_server_name
    # v1.2 manual backups could have domain=unknown. The staged Synapse config is mandatory.
    grep -Fxq -e "domain=$DOMAIN" -e 'domain=unknown' "$manifest" || die "Backup domain mismatch."
    require_node_files "$stage" "$DOMAIN"
    set_coturn_cert_perms "$stage/coturn/certs/$DOMAIN.crt" "$stage/coturn/certs/$DOMAIN.key" "$stage"
    local POSTGRES_PASSWORD pg_major
    POSTGRES_PASSWORD=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$stage/.secrets.env")
    docker compose -p matrix-restore-check -f "$stage/docker-compose.yml" config --quiet ||
        die "Invalid archived Compose configuration."
    image=$(awk '$1=="image:" && $2 ~ /^postgres:/ {print $2; exit}' "$stage/docker-compose.yml")
    [[ -n "$image" ]] || die "Cannot determine the PostgreSQL image in the backup."
    if [[ -f "$WORKDIR/docker-compose.yml" || -f "$WORKDIR/.secrets.env" || -d "$WORKDIR/synapse" ||
          ( -d "$WORKDIR/postgres" && -n "$(ls -A "$WORKDIR/postgres")" ) ]]; then
        existing=true
        [[ -s "$WORKDIR/docker-compose.yml" && -s "$WORKDIR/postgres/PG_VERSION" ]] &&
            container_running postgres || die "Existing installation requires a running PostgreSQL service for a safety backup."
        pg_major=$(<"$WORKDIR/postgres/PG_VERSION")
        [[ "$image" == "postgres:$pg_major"[-.]* || "$image" == "postgres:$pg_major" ]] ||
            die "PostgreSQL major version differs. Restore to a clean directory."
        grep -Fxq -f <(printf 'POSTGRES_PASSWORD=%s\n' "$POSTGRES_PASSWORD") "$WORKDIR/.secrets.env" ||
            die "Backup and current PostgreSQL passwords differ. Restore to a clean node or reconcile credentials first."
        verify_postgres_login
        "${compose[@]}" exec -T postgres pg_restore --file=/dev/null < "$stage/postgres.dump" ||
            die "Backup dump failed validation."
    else
        docker run --rm -i --network none --entrypoint pg_restore "$image" --file=/dev/null \
            < "$stage/postgres.dump" || die "Cannot read dump with $image."
    fi
    confirm "Restore $(basename "$archive") for $DOMAIN? Current services will restart." || die "Restore cancelled."
    if [[ "$existing" == true ]]; then
        pre_restore_bak=$(create_backup full) || die "Restore cancelled: safety backup failed."
        log_info "Pre-restore safety backup created: $pre_restore_bak"
    else
        cp -- "$stage/docker-compose.yml" "$WORKDIR/docker-compose.yml"
        mkdir -p "$WORKDIR/livekit"
        cp -- "$stage/livekit/.env" "$WORKDIR/livekit/.env"
        "${compose[@]}" up -d postgres
        wait_for_postgres
        verify_postgres_login
    fi
    restore_postgres_database "$stage/postgres.dump" "$existing"
    for item in docker-compose.yml caddy synapse livekit coturn .secrets.env; do
        cp -a -- "$stage/$item" "$WORKDIR/"
    done
    chmod 600 "$WORKDIR/.secrets.env" "$WORKDIR/livekit/.env" "$WORKDIR/docker-compose.yml"
    "${compose[@]}" up -d --force-recreate --no-deps synapse caddy livekit lk-jwt-service coturn
    wait_for_postgres
    verify_postgres_login
    wait_for_synapse
    touch "$STATE_DIR/coturn.restart"
    finish_coturn_sync false
    log_info "Restore completed from $archive"
}

container_ok() {
    local name="$1" state health
    state=$(docker inspect --format='{{.State.Status}}' "$name" 2>/dev/null || printf missing)
    [[ "$state" == running ]] || { log_error "$name: $state"; return 1; }
    health=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || printf unknown)
    [[ "$health" != unhealthy ]] || { log_error "$name: unhealthy"; return 1; }
    log_info "$name: running (health=$health)"
}

http_code() {
    curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$1" 2>/dev/null || true
}

check_ufw() {
    if ! ufw status 2>/dev/null | awk '$0 == "Status: active" {found=1} END {exit !found}'; then
        log_error "UFW is not active."
        return 1
    fi
    local rule
    for rule in "${SSH_PORT}/tcp" 80/tcp 443/tcp 3478/tcp 3478/udp 5349/tcp 49160:49200/udp 7881/tcp 50000:50100/udp; do
        ufw_rule_exists "$rule" || { log_error "Missing UFW rule: $rule"; return 1; }
    done
}

# One pass of all checks. Never exits; the number of problems is left in
# HEALTH_ERRORS so that the caller can retry while services are still starting.
run_healthchecks() {
    local domain="$1" errors=0 code body container
    cd "$WORKDIR"
    docker compose ps || errors=$((errors + 1))
    for container in postgres synapse coturn livekit lk-jwt-service caddy; do
        container_ok "$container" || errors=$((errors + 1))
    done
    code=$(http_code "https://${domain}/_matrix/client/versions")
    [[ "$code" == 200 ]] || { log_error "Synapse HTTP status: $code"; errors=$((errors + 1)); }
    body=$(curl -fsS --max-time 15 "https://${domain}/.well-known/matrix/server" 2>/dev/null || true)
    jq -e --arg server "${domain}:443" '."m.server" == $server' <<< "$body" >/dev/null || { log_error "Invalid .well-known/matrix/server"; errors=$((errors + 1)); }
    body=$(curl -fsS --max-time 15 "https://${domain}/.well-known/matrix/client" 2>/dev/null || true)
    jq -e --arg url "https://${domain}" '."m.homeserver".base_url == $url and ."org.matrix.msc4143.rtc_foci"[0].type == "livekit"' \
        <<< "$body" >/dev/null || { log_error "Invalid .well-known/matrix/client"; errors=$((errors + 1)); }
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "https://${domain}/livekit/jwt/get_token" 2>/dev/null || printf 000)
    [[ "$code" == 405 ]] || { log_error "JWT GET status: $code (expected 405)"; errors=$((errors + 1)); }
    body=$(curl -sS -w $'\n%{http_code}' --max-time 15 -X POST -H 'Content-Type: application/json' \
        -d '{}' "https://${domain}/livekit/jwt/get_token" 2>/dev/null || true)
    code=$(tail -n 1 <<< "$body")
    if [[ "$code" != 400 ]] || ! grep -q 'M_BAD_JSON' <<< "$body"; then
        log_error "Unexpected JWT POST response."
        errors=$((errors + 1))
    fi
    code=$(http_code "https://${domain}/livekit/sfu/")
    [[ "$code" == 200 ]] || { log_error "LiveKit SFU status: $code"; errors=$((errors + 1)); }
    ss -H -ltn "sport = :7881" | awk 'NF {found=1} END {exit !found}' || { log_error "7881/tcp is not listening."; errors=$((errors + 1)); }
    ss -H -lun "sport = :50000" | awk 'NF {found=1} END {exit !found}' || { log_error "50000/udp is not listening."; errors=$((errors + 1)); }
    ss -H -lun "sport = :50100" | awk 'NF {found=1} END {exit !found}' || { log_error "50100/udp is not listening."; errors=$((errors + 1)); }
    ss -H -ltn | awk -v address="${LOCAL_IP}:3478" '$4 == address {found=1} END {exit !found}' || { log_error "Coturn TCP is not bound to ${LOCAL_IP}:3478."; errors=$((errors + 1)); }
    ss -H -lun | awk -v address="${LOCAL_IP}:3478" '$5 == address || $4 == address {found=1} END {exit !found}' || { log_error "Coturn UDP is not bound to ${LOCAL_IP}:3478."; errors=$((errors + 1)); }
    ss -H -ltn | awk -v address="${LOCAL_IP}:5349" '$4 == address {found=1} END {exit !found}' || { log_error "Coturn TLS is not bound to ${LOCAL_IP}:5349."; errors=$((errors + 1)); }
    local coturn_cert="${WORKDIR}/coturn/certs/${domain}.crt"
    local caddy_cert
    if ! openssl x509 -in "$coturn_cert" -noout -checkend 86400 >/dev/null 2>&1; then
        log_error "Coturn certificate is missing, invalid, or expires within 24 hours."
        errors=$((errors + 1))
    else
        if ! coturn_serves_certificate "$LOCAL_IP" "$domain"; then
            log_error "Coturn does not serve the expected certificate on TCP 5349."
            errors=$((errors + 1))
        fi
        caddy_cert=$(find_caddy_certificate "$domain")
        if [[ -n "$caddy_cert" ]] && ! cmp -s "$caddy_cert" "$coturn_cert"; then
            log_error "Coturn certificate differs from active Caddy certificate; run: sudo bash $SCRIPT_PATH sync-certs"
            errors=$((errors + 1))
        fi
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        if ! systemctl is-active --quiet matrix-coturn-cert-sync.timer; then
            log_warn "Timer matrix-coturn-cert-sync.timer is not active; run: sudo bash $SCRIPT_PATH enable-timer"
        elif ! grep -Fxq -- "ExecStart=/usr/bin/env bash \"${SCRIPT_PATH}\" sync-certs" /etc/systemd/system/matrix-coturn-cert-sync.service 2>/dev/null; then
            log_warn "The certificate sync timer points to a different script path; run: sudo bash $SCRIPT_PATH enable-timer"
        fi
    fi
    check_ufw || errors=$((errors + 1))
    HEALTH_ERRORS=$errors
    return 0
}

# healthcheck [ATTEMPTS]: with ATTEMPTS > 1 early failures are retried quietly
# (5 s apart) so a slow start is not reported as an error; the last pass is verbose.
healthcheck() {
    local attempts="${1:-1}" domain="$DOMAIN" attempt
    if [[ -z "$domain" ]]; then
        domain=$(read_server_name)
    fi
    [[ -n "$domain" ]] || die "Cannot determine Matrix domain for healthcheck."
    [[ -n "$LOCAL_IP" ]] || die "LOCAL_IP is unknown; cannot verify Coturn listeners."
    if [[ -z "$SSH_PORT" ]]; then
        detect_ssh_port
    fi
    for (( attempt = 1; attempt < attempts; attempt++ )); do
        if run_healthchecks "$domain" >/dev/null 2>&1 && (( HEALTH_ERRORS == 0 )); then
            log_info "Healthcheck passed."
            return 0
        fi
        log_info "Services are not fully ready yet (attempt ${attempt}/${attempts}); retrying in 5 s..."
        sleep 5
    done
    run_healthchecks "$domain"
    (( HEALTH_ERRORS == 0 )) || die "Healthcheck failed with ${HEALTH_ERRORS} issue(s)."
    log_info "Healthcheck passed."
}

validate_matrix_localpart() {
    local username="$1"

    [[ -n "$username" ]] || die "USERNAME is required."

    # Практичный безопасный subset для локальных пользователей:
    # lowercase letters, digits, dot, underscore, equals, hyphen, slash.
    # Не разрешаем ':' и '@', потому что нужен именно localpart, а не полный MXID.
    [[ "$username" =~ ^[a-z0-9._=/-]+$ ]] || die "Invalid USERNAME: use Matrix localpart only, e.g. admin or user.name"

    [[ "$username" != *:* ]] || die "USERNAME must be localpart only, not full Matrix ID."
    [[ "$username" != @* ]] || die "USERNAME must be localpart only, not full Matrix ID."
}

read_password_twice() {
    local pass1 pass2
    local whitespace_edge='^[[:space:]]|[[:space:]]$'

    IFS= read -r -s -p "Password: " pass1
    printf '\n'
    IFS= read -r -s -p "Confirm password: " pass2
    printf '\n'

    [[ -n "$pass1" ]] || die "Password must not be empty."
    [[ "$pass1" == "$pass2" ]] || die "Passwords do not match."
    # register_new_matrix_user strips whitespace when reading --password-file.
    [[ ! "$pass1" =~ $whitespace_edge ]] || die "Password must not start or end with whitespace."

    MATRIX_USER_PASSWORD="$pass1"
}

create_matrix_user() {
    local username="$1"
    local admin="${2:-false}"

    check_root
    acquire_lock die
    init_run
    exec > >(exec 9>&-; exec tee -a "$RUN_LOG") 2>&1

    validate_matrix_localpart "$username"

    [[ -f "${WORKDIR}/docker-compose.yml" ]] || die "docker-compose.yml not found. Run install first."

    cd "$WORKDIR"

    docker compose ps -q synapse >/dev/null 2>&1 || die "Synapse service is not available."
    container_running synapse || die "Synapse container is not running."

    read_password_twice

    # The password travels through stdin, never through argv (visible in ps), and
    # --user=VALUE keeps a leading "-" in the username from being parsed as an option.
    local -a cmd=(
        docker compose exec -T synapse
        register_new_matrix_user
        -c /data/homeserver.yaml
        "--user=${username}"
        --password-file /dev/stdin
    )

    if [[ "$admin" == true ]]; then
        cmd+=(-a)
    else
        cmd+=(--no-admin)
    fi

    cmd+=(http://localhost:8008)

    printf '%s\n' "$MATRIX_USER_PASSWORD" | "${cmd[@]}"
    unset MATRIX_USER_PASSWORD

    if [[ -z "$DOMAIN" ]]; then
        DOMAIN=$(read_server_name)
    fi

    if [[ "$admin" == true ]]; then
        log_info "Admin created: @${username}:${DOMAIN:-<server_name>}"
    else
        log_info "User created: @${username}:${DOMAIN:-<server_name>}"
    fi
}

mode_install() {
    check_root
    check_os
    acquire_lock die
    init_run
    exec > >(exec 9>&-; exec tee -a "$RUN_LOG") 2>&1
    bootstrap_dependencies
    load_config
    validate_domain
    detect_public_ip
    detect_local_ip
    detect_ssh_port
    check_dns
    check_required_ports
    local existing=false
    [[ -f "${WORKDIR}/docker-compose.yml" || -f "${WORKDIR}/.secrets.env" ]] && existing=true
    if [[ "$existing" == true && "$FORCE" != true ]]; then
        die "Existing installation detected. Re-run with --force for an idempotent, backed-up update."
    fi
    prepare_secrets
    check_server_name
    if [[ -s "$WORKDIR/postgres/PG_VERSION" && ! -s "$WORKDIR/synapse/data/$DOMAIN.signing.key" ]]; then
        die "Existing database has no usable Synapse signing key. Restore the original key."
    fi
    if [[ "$existing" == true ]]; then
        prepare_update_backup
    fi
    install_docker
    if [[ "$existing" == false ]]; then
        setup_swap
    fi
    setup_ufw
    render_configs
    start_stack
    setup_coturn_cert_sync_timer
    healthcheck 8
    log_info "Installation completed: https://${DOMAIN}"
    cat <<EOF
Homeserver: https://${DOMAIN}

Create admin:
  sudo bash $SCRIPT_PATH admin admin

Create user:
  sudo bash $SCRIPT_PATH user username

Login ID format:
  @username:${DOMAIN}
EOF
}

mode_check() {
    check_root
    local command
    for command in curl jq openssl ss docker ufw; do
        command -v "$command" >/dev/null 2>&1 || die "Required checker command is missing: $command"
    done
    if [[ -z "$DOMAIN" ]]; then
        DOMAIN=$(read_server_name)
    fi
    if [[ -z "$LOCAL_IP" && -f "${WORKDIR}/docker-compose.yml" ]]; then
        LOCAL_IP=$(awk -F= '/--listening-ip=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "${WORKDIR}/docker-compose.yml")
    fi
    healthcheck 1
}

parse_install_options() {
    while (( $# > 0 )); do
        case "$1" in
            --force) FORCE=true ;;
            --yes|-y) ASSUME_YES=true ;;
            *) die "Unknown install option: $1" ;;
        esac
        shift
    done
}

main() {
    local mode="${1:-}"
    (( $# > 0 )) && shift || true
    case "$mode" in
        install) parse_install_options "$@"; mode_install ;;
        check) mode_check ;;
        sync-certs) mode_sync_certs ;;
        enable-timer) mode_enable_timer ;;
        user) create_matrix_user "${1:-}" false ;;
        admin) create_matrix_user "${1:-}" true ;;
        backup) check_root; acquire_lock die; init_run; create_backup || die "Backup failed." ;;
        restore) check_root; acquire_lock die; init_run; restore_backup "${1:-}" ;;
        *)
            printf 'Usage: sudo bash %s {install [--force] [--yes]|check|sync-certs|enable-timer|user USERNAME|admin USERNAME|backup|restore [ARCHIVE]}\n' "$SCRIPT_PATH"
            exit 2
            ;;
    esac
}

# Allow `source`-ing for tests without running main.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
