#!/bin/bash
# =============================================================================
# setup.sh — Docker web platform with Traefik reverse proxy + auto HTTPS
#
# Run as root on Raspberry Pi OS Lite (64-bit):
#   sudo bash setup.sh
#
# WHAT THIS SCRIPT DOES (in order):
#   1.  Install Docker (if not already present)
#   2.  Create dedicated platform user
#   3.  Configure DuckDNS dynamic DNS (update script + optional cron)
#   4.  Download and install Traefik v3 (native binary, not a container)
#   5.  Create Traefik configuration (reverse proxy + auto HTTPS via Let's Encrypt)
#   6.  Install systemd services (Traefik + Docker firewall)
#   7.  Create shared Docker network for apps
#   8.  Apply DOCKER-USER firewall rules (lock down container access)
#   9.  Start Traefik + deploy test app (whoami)
#   10. Configure fail2ban for Traefik
#   11. Configure Docker container log rotation
#
# Every step is idempotent — checks what exists before acting, safe to re-run.
#
# WHAT THIS SCRIPT DOES NOT DO:
#   - Modify existing iptables rules (INPUT, OUTPUT, FORWARD are untouched)
#   - Touch your router (port forwarding is a manual step — see below)
#
# COEXISTENCE:
#   Designed to run side-by-side with other services already installed on
#   the machine. Only affects:
#     - The platform user's home directory
#     - Docker engine + a "proxy" network
#     - /usr/local/bin/traefik binary
#     - Two new systemd services (traefik + docker-firewall)
#     - The DOCKER-USER iptables chain (no other chain is touched)
#
#   If another service already updates the SAME DuckDNS domain,
#   set DUCKDNS_CRON=false below. If you use a different DuckDNS
#   domain for this platform, leave DUCKDNS_CRON=true.
#
# ROUTER CONFIGURATION (manual, after this script completes):
#   (Router admin is often at 192.168.1.1 — check your router's docs)
#   1. DHCP static lease — so the RPi always gets the same local IP
#      Router admin → DHCP settings → static lease for RPi MAC
#   2. NAT/PAT port forwarding:
#      80  TCP (external) → <RPi_LOCAL_IP>:80   (HTTP — auto-redirects to HTTPS)
#      443 TCP (external) → <RPi_LOCAL_IP>:443  (HTTPS)
#
# HOW TO GET YOUR DUCKDNS TOKEN:
#   1. Go to https://www.duckdns.org
#   2. Sign in with GitHub or Google
#   3. Your token is displayed at the top of the page (long UUID string)
#   4. Create a subdomain (e.g. "my-platform") → you get my-platform.duckdns.org
#   5. Replace DUCKDNS_TOKEN and DUCKDNS_DOMAIN below with your values
#
# =============================================================================

set -e

# Log all output to file while still displaying on screen
LOG_FILE="/var/log/setup-platform.log"
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "--- Platform setup started: $(date) ---"

# =============================================================================
# CONFIGURATION — update these values before running
# =============================================================================

# DuckDNS — get your token at https://www.duckdns.org
DUCKDNS_TOKEN="f6a05c17-f2f4-4fbd-ae81-726ea371a06f"      # e.g. "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
DUCKDNS_DOMAIN="synthetiqgroup"               # without .duckdns.org

# Set to false ONLY if another service on this machine already updates the
# SAME DuckDNS domain. If this platform uses a DIFFERENT DuckDNS domain,
# leave this as true — each domain needs its own IP update.
#
# Note: app subdomains (e.g., whoami.domain.duckdns.org) are wildcard DNS —
# they resolve automatically, no per-app update needed.
DUCKDNS_CRON=true

# Let's Encrypt — email for certificate expiry notifications only
ACME_EMAIL="michaelkattie@gmail.com"

# Platform user — owns all platform files, runs Traefik
PLATFORM_USER="platform"

# Traefik — check latest at https://github.com/traefik/traefik/releases
TRAEFIK_VERSION="v3.6.12"

# Local network — used by DOCKER-USER firewall to allow LAN access to containers
# Leave empty to auto-detect from the default network interface
LAN_SUBNET=""

# Docker container log rotation
# By default Docker keeps container logs forever (json-file driver, no limit).
# This sets a max size per container log file. Format: number + unit (k, m, g).
# Docker keeps 3 rotated files per container (so actual max = size × 3).
DOCKER_LOG_MAX_SIZE="10m"

# =============================================================================
# END OF CONFIGURATION
# =============================================================================

# Derived values
DUCKDNS_FQDN="${DUCKDNS_DOMAIN}.duckdns.org"
PLATFORM_HOME="/home/${PLATFORM_USER}"

# Auto-detect LAN subnet if not set
if [[ -z "${LAN_SUBNET}" ]]; then
    # Get the IP/prefix of the default route interface (e.g., 192.168.1.42/24)
    DEFAULT_IFACE=$(ip route show default | awk '{print $5}' | head -1)
    if [[ -n "${DEFAULT_IFACE}" ]]; then
        HOST_CIDR=$(ip -4 addr show dev "${DEFAULT_IFACE}" | awk '/inet / {print $2}' | head -1)
        if [[ -n "${HOST_CIDR}" ]]; then
            # Convert host address to network address (e.g., 192.168.1.42/24 → 192.168.1.0/24)
            LAN_SUBNET=$(python3 -c "import ipaddress; print(ipaddress.ip_interface('${HOST_CIDR}').network)")
        fi
    fi
    if [[ -z "${LAN_SUBNET}" ]]; then
        echo "Error: could not detect LAN subnet. Set LAN_SUBNET manually in the config."
        exit 1
    fi
    echo "  LAN subnet     : ${LAN_SUBNET} (auto-detected from ${DEFAULT_IFACE})"
else
    echo "  LAN subnet     : ${LAN_SUBNET} (manual)"
fi

echo "=============================================="
echo "  RPi Docker Platform Setup"
echo "=============================================="
echo "  DuckDNS domain : ${DUCKDNS_FQDN}"
echo "  Platform user  : ${PLATFORM_USER}"
echo "  Traefik version: ${TRAEFIK_VERSION}"
echo "  ACME email     : ${ACME_EMAIL}"
echo "  DuckDNS cron   : ${DUCKDNS_CRON}"
echo "=============================================="

# Pre-flight checks
if [[ $EUID -ne 0 ]]; then
    echo "Error: run as root (sudo bash setup.sh)"
    exit 1
fi

if [[ -z "${BASH_VERSION}" ]]; then
    echo "Error: run with bash (sudo bash setup.sh)"
    exit 1
fi

# Detect architecture for Traefik download
ARCH=$(dpkg --print-architecture)
case "${ARCH}" in
    arm64)  TRAEFIK_ARCH="arm64" ;;
    armhf)  TRAEFIK_ARCH="armv7" ;;
    amd64)  TRAEFIK_ARCH="amd64" ;;
    *)      echo "Error: unsupported architecture: ${ARCH}"; exit 1 ;;
esac
echo "  Architecture   : ${ARCH} (traefik binary: linux_${TRAEFIK_ARCH})"

# Check port availability (skip if our Traefik is already running)
if ! systemctl is-active --quiet traefik 2>/dev/null; then
    for PORT in 80 443; do
        if ss -tlnp | grep -q ":${PORT} "; then
            echo ""
            echo "Error: port ${PORT} is already in use:"
            ss -tlnp | grep ":${PORT} "
            echo "Traefik needs ports 80 and 443. Stop the conflicting service first."
            exit 1
        fi
    done
fi

# ------------------------------------------------------------------------------
# 1. Install Docker
# ------------------------------------------------------------------------------
echo ""
echo "[1/11] Installing Docker..."

if command -v docker &>/dev/null; then
    echo "  Docker already installed: $(docker --version)"
else
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates dnsutils
    curl -fsSL https://get.docker.com | sh
    systemctl enable docker
    echo "  ✓ Docker installed: $(docker --version)"
fi

# Ensure compose plugin is available
if ! docker compose version &>/dev/null; then
    apt-get install -y -qq docker-compose-plugin
    echo "  ✓ Docker Compose plugin installed"
fi

# Ensure Docker is running
systemctl start docker

# ------------------------------------------------------------------------------
# 2. Create platform user
#    - Owns all platform files (Traefik config, apps, scripts)
#    - Member of docker group (access to Docker socket)
#    - No password login (access via su or sudo from another user)
# ------------------------------------------------------------------------------
echo ""
echo "[2/11] Creating platform user '${PLATFORM_USER}'..."

if id "${PLATFORM_USER}" &>/dev/null; then
    echo "  User ${PLATFORM_USER} already exists, skipping creation"
else
    useradd -m -s /bin/bash "${PLATFORM_USER}"
    passwd -l "${PLATFORM_USER}"
    echo "  ✓ User ${PLATFORM_USER} created (no password login)"
fi

# Add to docker group (idempotent)
usermod -aG docker "${PLATFORM_USER}"

# Create directory structure
mkdir -p "${PLATFORM_HOME}"/{traefik,apps,scripts,logs}
chown -R "${PLATFORM_USER}:${PLATFORM_USER}" "${PLATFORM_HOME}"

# Create environment file (used by: Traefik systemd, DuckDNS script, manage.sh)
cat > "${PLATFORM_HOME}/.env" << EOF
DUCKDNS_TOKEN=${DUCKDNS_TOKEN}
DUCKDNS_DOMAIN=${DUCKDNS_DOMAIN}
DUCKDNS_FQDN=${DUCKDNS_FQDN}
PLATFORM_USER=${PLATFORM_USER}
LAN_SUBNET=${LAN_SUBNET}
ACME_EMAIL=${ACME_EMAIL}
EOF

chmod 600 "${PLATFORM_HOME}/.env"
chown "${PLATFORM_USER}:${PLATFORM_USER}" "${PLATFORM_HOME}/.env"

echo "  ✓ Directory structure created"
echo "  ✓ Environment file: ${PLATFORM_HOME}/.env"

# ------------------------------------------------------------------------------
# 3. DuckDNS
#    Updates the public IP on DuckDNS every 5 minutes via cron.
#    The script is always created (useful for manual testing with manage.sh).
#    The cron job is only set up if DUCKDNS_CRON=true.
# ------------------------------------------------------------------------------
echo ""
echo "[3/11] Configuring DuckDNS..."

cat > "${PLATFORM_HOME}/scripts/duckdns-update.sh" << 'DUCKSCRIPT'
#!/bin/bash
# DuckDNS IP update — called by cron every 5 min, or manually via manage.sh
set -e
ENV_FILE="$(dirname "$(dirname "$(readlink -f "$0")")")/.env"
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${ENV_FILE}"
fi
RESULT=$(curl -s "https://www.duckdns.org/update?domains=${DUCKDNS_DOMAIN}&token=${DUCKDNS_TOKEN}&ip=")
echo "$(date '+%Y-%m-%d %H:%M:%S') ${RESULT}"
DUCKSCRIPT

chmod 750 "${PLATFORM_HOME}/scripts/duckdns-update.sh"
chown "${PLATFORM_USER}:${PLATFORM_USER}" "${PLATFORM_HOME}/scripts/duckdns-update.sh"

# Test immediately
RESULT=$(sudo -u "${PLATFORM_USER}" "${PLATFORM_HOME}/scripts/duckdns-update.sh" | tail -1)
if echo "${RESULT}" | grep -q "OK"; then
    PUBLIC_IP=$(curl -s https://api.ipify.org)
    echo "  ✓ DuckDNS OK — ${DUCKDNS_FQDN} → ${PUBLIC_IP}"
else
    echo "  ✗ DuckDNS returned: ${RESULT}"
    echo "  Check DUCKDNS_TOKEN and DUCKDNS_DOMAIN, then re-run."
    exit 1
fi

# Verify DNS resolution — if the domain doesn't resolve, Let's Encrypt
# certificate issuance will fail. Catch this now before Traefik starts.
echo "  Verifying DNS resolution for ${DUCKDNS_FQDN}..."
RESOLVED_IP=""
for _ in 1 2 3; do
    RESOLVED_IP=$(dig +short "${DUCKDNS_FQDN}" 2>/dev/null | head -1)
    if [[ -n "${RESOLVED_IP}" ]]; then
        break
    fi
    sleep 2
done

if [[ -z "${RESOLVED_IP}" ]]; then
    echo "  ⚠ DNS resolution failed for ${DUCKDNS_FQDN}"
    echo "  DuckDNS update returned OK, but the domain doesn't resolve yet."
    echo "  This may be DNS propagation delay — Traefik will retry automatically."
    echo "  If the certificate is not issued within 5 minutes, check:"
    echo "    sudo bash manage.sh logs traefik"
elif [[ "${RESOLVED_IP}" != "${PUBLIC_IP}" ]]; then
    echo "  ⚠ DNS mismatch: ${DUCKDNS_FQDN} resolves to ${RESOLVED_IP}, but public IP is ${PUBLIC_IP}"
    echo "  DuckDNS may need a few minutes to propagate. Traefik will retry."
else
    echo "  ✓ DNS OK — ${DUCKDNS_FQDN} → ${RESOLVED_IP} (matches public IP)"
fi

# Cron (optional — skip if another service already updates this domain)
if [[ "${DUCKDNS_CRON}" == "true" ]]; then
    (crontab -u "${PLATFORM_USER}" -l 2>/dev/null | grep -v "duckdns-update.sh"; \
     echo "*/5 * * * * ${PLATFORM_HOME}/scripts/duckdns-update.sh >> ${PLATFORM_HOME}/logs/duckdns.log 2>&1") \
     | crontab -u "${PLATFORM_USER}" -
    echo "  ✓ Cron: every 5 minutes (as ${PLATFORM_USER})"
else
    echo "  ⏭ DuckDNS cron skipped (DUCKDNS_CRON=false)"
    echo "    Another service on this machine already updates ${DUCKDNS_FQDN}"
fi

# ------------------------------------------------------------------------------
# 4. Traefik binary
#    Downloaded from GitHub releases as a native ARM binary.
#    Runs directly on the host (not in a container) for minimal overhead.
# ------------------------------------------------------------------------------
echo ""
echo "[4/11] Installing Traefik ${TRAEFIK_VERSION}..."

TRAEFIK_URL="https://github.com/traefik/traefik/releases/download/${TRAEFIK_VERSION}/traefik_${TRAEFIK_VERSION}_linux_${TRAEFIK_ARCH}.tar.gz"
TRAEFIK_BIN="/usr/local/bin/traefik"

if [[ -f "${TRAEFIK_BIN}" ]] && "${TRAEFIK_BIN}" version 2>/dev/null | grep -q "${TRAEFIK_VERSION}"; then
    echo "  Traefik ${TRAEFIK_VERSION} already installed, skipping download"
else
    TMP_DIR=$(mktemp -d)
    echo "  Downloading from: ${TRAEFIK_URL}"
    curl -sSL "${TRAEFIK_URL}" -o "${TMP_DIR}/traefik.tar.gz" || {
        echo "  ✗ Download failed. Check TRAEFIK_VERSION (${TRAEFIK_VERSION})"
        echo "    Latest releases: https://github.com/traefik/traefik/releases"
        rm -rf "${TMP_DIR}"
        exit 1
    }
    tar -xzf "${TMP_DIR}/traefik.tar.gz" -C "${TMP_DIR}"
    install -m 755 "${TMP_DIR}/traefik" "${TRAEFIK_BIN}"
    rm -rf "${TMP_DIR}"
    echo "  ✓ Traefik installed: $(${TRAEFIK_BIN} version 2>/dev/null | head -1)"
fi

# ------------------------------------------------------------------------------
# 5. Traefik configuration
#    - Entrypoints: HTTP (80) → auto-redirect to HTTPS (443)
#    - Provider: Docker (auto-discovers containers via labels)
#    - Certificates: single Let's Encrypt wildcard cert (*.domain.duckdns.org)
#      via DuckDNS DNS challenge — covers all app subdomains at once.
#      No per-app certificate request needed.
#    - Dashboard: localhost:8080 only (use SSH tunnel for remote access)
#
#    Why wildcard instead of per-app certs:
#      - DuckDNS free accounts are limited to 5 domains, so we use ONE domain
#        with wildcard subdomains (app1.domain, app2.domain, etc.)
#      - One cert = one LE request, one renewal cycle, zero rate-limit risk
#      - Adding a new app requires no certificate action at all
# ------------------------------------------------------------------------------
echo ""
echo "[5/11] Creating Traefik configuration..."

cat > "${PLATFORM_HOME}/traefik/traefik.yml" << EOF
# =============================================================================
# Traefik v3 — static configuration
# Generated by setup.sh on $(date '+%Y-%m-%d %H:%M:%S')
# =============================================================================

# Entry points
entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
  websecure:
    address: ":443"
    http:
      tls:
        certResolver: letsencrypt
        domains:
          - main: "${DUCKDNS_FQDN}"
            sans:
              - "*.${DUCKDNS_FQDN}"
  # Dashboard — bound to localhost only
  # Remote access: ssh -L 8080:127.0.0.1:8080 user@rpi
  traefik:
    address: "127.0.0.1:8080"

# API / Dashboard
api:
  dashboard: true
  insecure: true

# Docker provider — auto-discover containers via labels
providers:
  docker:
    endpoint: "unix:///var/run/docker.sock"
    exposedByDefault: false
    network: proxy

# Let's Encrypt wildcard certificate via DuckDNS DNS challenge
# A single wildcard cert (*.${DUCKDNS_FQDN}) covers every app subdomain.
# The DUCKDNS_TOKEN env var is passed via the systemd EnvironmentFile.
#
# Why wildcard:
#   - DuckDNS limits free accounts to 5 domains, so we use ONE domain
#   - One cert covers all subdomains: app1.${DUCKDNS_FQDN}, app2.${DUCKDNS_FQDN}, etc.
#   - Adding a new app = zero Let's Encrypt interaction
#   - No rate-limit risk (only 1 cert to obtain + renew)
certificatesResolvers:
  letsencrypt:
    acme:
      email: "${ACME_EMAIL}"
      storage: "${PLATFORM_HOME}/traefik/acme.json"
      dnsChallenge:
        provider: duckdns
        resolvers:
          - "1.1.1.1:53"
          - "8.8.8.8:53"

# Logging (stdout → captured by journald)
log:
  level: INFO
EOF

# acme.json — stores certificates. Preserve if re-running (don't lose existing certs)
if [[ ! -f "${PLATFORM_HOME}/traefik/acme.json" ]]; then
    touch "${PLATFORM_HOME}/traefik/acme.json"
fi
chmod 600 "${PLATFORM_HOME}/traefik/acme.json"
chown -R "${PLATFORM_USER}:${PLATFORM_USER}" "${PLATFORM_HOME}/traefik"

echo "  ✓ Config:  ${PLATFORM_HOME}/traefik/traefik.yml"
echo "  ✓ Storage: ${PLATFORM_HOME}/traefik/acme.json"

# ------------------------------------------------------------------------------
# 6. Systemd services
#    - traefik.service: runs Traefik as platform user, binds 80/443 via
#      CAP_NET_BIND_SERVICE (no root needed)
#    - docker-firewall.service: applies DOCKER-USER iptables rules after Docker
#      starts (and re-applies when Docker restarts)
# ------------------------------------------------------------------------------
echo ""
echo "[6/11] Installing systemd services..."

# --- Traefik service ---
cat > /etc/systemd/system/traefik.service << EOF
[Unit]
Description=Traefik Reverse Proxy
Documentation=https://doc.traefik.io/traefik/
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service
PartOf=docker.service

[Service]
Type=simple
User=${PLATFORM_USER}
Group=${PLATFORM_USER}
SupplementaryGroups=docker
EnvironmentFile=${PLATFORM_HOME}/.env
ExecStart=${TRAEFIK_BIN} --configFile=${PLATFORM_HOME}/traefik/traefik.yml
Restart=on-failure
RestartSec=5

# Allow binding ports 80 and 443 without root
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

# Security hardening
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=${PLATFORM_HOME}/traefik /var/log
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

# --- Docker firewall script ---
cat > "${PLATFORM_HOME}/scripts/docker-firewall.sh" << FWSCRIPT
#!/bin/bash
# =============================================================================
# docker-firewall.sh — Lock down DOCKER-USER iptables chain
#
# Only the LAN can reach containers directly (for admin panels, debugging).
# All internet → container traffic is DROPPED.
#
# Web traffic from the internet goes through:
#   Traefik (native, INPUT chain) → Docker socket → container
# This path is NOT affected by DOCKER-USER, so apps work normally.
#
# This script ONLY touches the DOCKER-USER chain.
# It does NOT modify INPUT, OUTPUT, or FORWARD.
# =============================================================================
set -e

LAN_SUBNET="\${1:-${LAN_SUBNET}}"

# Flush only DOCKER-USER (Docker recreates the chain on restart)
iptables -F DOCKER-USER 2>/dev/null || true

# Allow return traffic for established connections
iptables -A DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN

# Allow LAN access to containers (admin panels, debugging, local testing)
iptables -A DOCKER-USER -s "\${LAN_SUBNET}" -j RETURN

# Block direct internet → container access (only traffic destined for Docker networks)
# Scoped to Docker bridge interfaces so we never interfere with other forwarded
# traffic on the machine (VPN, routing, etc.)
iptables -A DOCKER-USER -o docker0 -j DROP
iptables -A DOCKER-USER -o br-+ -j DROP

# Let everything else through (non-Docker forwarded traffic)
iptables -A DOCKER-USER -j RETURN

echo "DOCKER-USER rules applied (LAN=\${LAN_SUBNET})"
FWSCRIPT

chmod 750 "${PLATFORM_HOME}/scripts/docker-firewall.sh"
chown "${PLATFORM_USER}:${PLATFORM_USER}" "${PLATFORM_HOME}/scripts/docker-firewall.sh"

# --- Docker firewall service ---
cat > /etc/systemd/system/docker-firewall.service << EOF
[Unit]
Description=Docker DOCKER-USER firewall rules
Documentation=https://docs.docker.com/network/packet-filtering-firewalls/#docker-on-a-router
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
ExecStart=${PLATFORM_HOME}/scripts/docker-firewall.sh ${LAN_SUBNET}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
echo "  ✓ traefik.service installed"
echo "  ✓ docker-firewall.service installed"

# ------------------------------------------------------------------------------
# 7. Docker network
#    Shared network between Traefik and all app containers.
#    Traefik discovers containers via the Docker socket, not the network itself.
# ------------------------------------------------------------------------------
echo ""
echo "[7/11] Creating Docker network..."

if docker network inspect proxy &>/dev/null; then
    echo "  Network 'proxy' already exists, skipping"
else
    docker network create proxy
    echo "  ✓ Network 'proxy' created"
fi

# ------------------------------------------------------------------------------
# 8. Docker firewall (DOCKER-USER)
#    Only this chain is modified — no other iptables rules are touched.
#    PartOf=docker.service ensures rules are re-applied when Docker restarts.
# ------------------------------------------------------------------------------
echo ""
echo "[8/11] Applying Docker firewall rules..."

systemctl enable docker-firewall > /dev/null
systemctl start docker-firewall

echo "  ✓ DOCKER-USER rules applied:"
echo "    ESTABLISHED/RELATED  → allowed"
echo "    LAN ${LAN_SUBNET}   → allowed"
echo "    Everything else      → dropped"

# ------------------------------------------------------------------------------
# 9. Start Traefik + deploy example app
# ------------------------------------------------------------------------------
echo ""
echo "[9/11] Starting Traefik + deploying test app..."

# Start Traefik
systemctl enable traefik > /dev/null
systemctl restart traefik

# Wait for Traefik to initialize
sleep 3

if systemctl is-active --quiet traefik; then
    echo "  ✓ Traefik is running"
else
    echo "  ⚠ Traefik failed to start — check: journalctl -u traefik -n 50"
    systemctl status traefik --no-pager || true
fi

# Deploy whoami test app
WHOAMI_DIR="${PLATFORM_HOME}/apps/whoami"
mkdir -p "${WHOAMI_DIR}"

cat > "${WHOAMI_DIR}/docker-compose.yml" << EOF
# whoami — tiny test app that echoes HTTP request info
# Accessible at https://whoami.${DUCKDNS_FQDN}
services:
  whoami:
    image: traefik/whoami
    container_name: whoami
    restart: unless-stopped
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.whoami.rule=Host(\`whoami.${DUCKDNS_FQDN}\`)"
      - "traefik.http.routers.whoami.entrypoints=websecure"
    networks:
      - proxy

networks:
  proxy:
    external: true
EOF

chown -R "${PLATFORM_USER}:${PLATFORM_USER}" "${WHOAMI_DIR}"

sudo -u "${PLATFORM_USER}" docker compose -f "${WHOAMI_DIR}/docker-compose.yml" up -d
echo "  ✓ whoami app deployed → https://whoami.${DUCKDNS_FQDN}"

# ------------------------------------------------------------------------------
# 10. fail2ban
#     Protects Traefik against brute-force / scanning by banning abusive IPs.
#     Idempotent: installs fail2ban only if missing, creates filter/jail only
#     if they don't exist. Never overwrites existing fail2ban configuration.
#     Uses drop-in files (/etc/fail2ban/jail.d/ and filter.d/) so existing
#     jails are untouched.
# ------------------------------------------------------------------------------
echo ""
echo "[10/11] Configuring fail2ban for Traefik..."

# Install if not present
if ! command -v fail2ban-client &>/dev/null; then
    apt-get install -y -qq fail2ban
    echo "  ✓ fail2ban installed"
else
    echo "  fail2ban already installed"
fi

# Traefik filter — match 4xx responses in Traefik access log
# Only created if it doesn't exist (never overwrite user customizations)
F2B_FILTER="/etc/fail2ban/filter.d/traefik-auth.conf"
if [[ ! -f "${F2B_FILTER}" ]]; then
    cat > "${F2B_FILTER}" << 'F2BFILTER'
# Traefik 4xx filter for fail2ban
# Matches lines from Traefik access log where the response code is 4xx
[Definition]
failregex = ^<HOST> - .* "(GET|POST|HEAD|PUT|DELETE|PATCH) .* (401|403|404|405|429)\b
ignoreregex =
F2BFILTER
    echo "  ✓ Filter created: ${F2B_FILTER}"
else
    echo "  Filter already exists: ${F2B_FILTER} (not modified)"
fi

# Traefik jail — drop-in file, does not touch jail.local or other jails
# Only created if it doesn't exist
F2B_JAIL="/etc/fail2ban/jail.d/traefik.conf"
if [[ ! -f "${F2B_JAIL}" ]]; then
    cat > "${F2B_JAIL}" << F2BJAIL
# Traefik jail — ban IPs with repeated 4xx errors
# Drop-in file: does not affect existing fail2ban configuration
[traefik-auth]
enabled  = true
filter   = traefik-auth
logpath  = /var/log/traefik-access.log
port     = http,https
maxretry = 10
findtime = 5m
bantime  = 15m
bantime.increment = true
bantime.multiplier = 3
bantime.maxtime = 24h
F2BJAIL
    echo "  ✓ Jail created: ${F2B_JAIL}"
else
    echo "  Jail already exists: ${F2B_JAIL} (not modified)"
fi

# Enable Traefik access log (needed by fail2ban) if not already in config
if ! grep -q "^accessLog:" "${PLATFORM_HOME}/traefik/traefik.yml"; then
    cat >> "${PLATFORM_HOME}/traefik/traefik.yml" << 'ACCESSLOG'

# Access log — needed by fail2ban to detect abusive IPs
accessLog:
  filePath: "/var/log/traefik-access.log"
ACCESSLOG
    touch /var/log/traefik-access.log
    chown "${PLATFORM_USER}:${PLATFORM_USER}" /var/log/traefik-access.log
    echo "  ✓ Traefik access log enabled: /var/log/traefik-access.log"
else
    echo "  Traefik access log already configured"
fi

systemctl enable fail2ban > /dev/null
systemctl restart fail2ban
echo "  ✓ fail2ban running with traefik-auth jail"

# ------------------------------------------------------------------------------
# 11. Docker log rotation
#     By default Docker uses json-file driver with NO size limit.
#     Container logs grow forever until the disk is full.
#     This configures /etc/docker/daemon.json with max-size + max-file.
#     Existing daemon.json settings are preserved (merged, not overwritten).
#     Applies to new containers only (existing containers keep their settings).
# ------------------------------------------------------------------------------
echo ""
echo "[11/11] Configuring Docker log rotation..."

DAEMON_JSON="/etc/docker/daemon.json"
NEEDS_DOCKER_RESTART=false

if [[ -f "${DAEMON_JSON}" ]]; then
    # Check if log-opts is already configured
    if python3 -c "import json; d=json.load(open('${DAEMON_JSON}')); assert 'log-opts' in d" 2>/dev/null; then
        echo "  Docker log-opts already configured in ${DAEMON_JSON} (not modified)"
    else
        # Merge log-opts into existing daemon.json (preserve other settings)
        python3 -c "
import json
with open('${DAEMON_JSON}') as f:
    d = json.load(f)
d.setdefault('log-driver', 'json-file')
d['log-opts'] = {'max-size': '${DOCKER_LOG_MAX_SIZE}', 'max-file': '3'}
with open('${DAEMON_JSON}', 'w') as f:
    json.dump(d, f, indent=2)
"
        echo "  ✓ Docker log rotation added to existing ${DAEMON_JSON}"
        NEEDS_DOCKER_RESTART=true
    fi
else
    cat > "${DAEMON_JSON}" << EOF
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "${DOCKER_LOG_MAX_SIZE}",
    "max-file": "3"
  }
}
EOF
    echo "  ✓ Docker log rotation configured: ${DAEMON_JSON}"
    NEEDS_DOCKER_RESTART=true
fi

echo "    max-size=${DOCKER_LOG_MAX_SIZE} × 3 files per container"

if [[ "${NEEDS_DOCKER_RESTART}" == "true" ]]; then
    echo "  Restarting Docker to apply..."
    systemctl restart docker
    sleep 3
    echo "  ✓ Docker restarted"
fi

# Restart Traefik to pick up access log config (added by fail2ban step)
systemctl restart traefik
sleep 2

# ------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------
LOCAL_IP=$(hostname -I | awk '{print $1}')

echo ""
echo "=============================================="
echo "  SETUP COMPLETE"
echo "=============================================="
echo ""
echo "  Platform user  : ${PLATFORM_USER}"
echo "  DuckDNS domain : ${DUCKDNS_FQDN}"
echo "  Public IP      : $(curl -s https://api.ipify.org)"
echo "  RPi local IP   : ${LOCAL_IP}"
echo ""
echo "  Services:"
echo "    traefik          : $(systemctl is-active traefik)"
echo "    docker-firewall  : $(systemctl is-active docker-firewall)"
echo "    docker           : $(systemctl is-active docker)"
echo "    fail2ban         : $(systemctl is-active fail2ban)"
echo ""
echo "  Test app:"
echo "    https://whoami.${DUCKDNS_FQDN}"
echo ""
echo "  Dashboard (local only):"
echo "    http://127.0.0.1:8080"
echo "    Remote: ssh -L 8080:127.0.0.1:8080 user@${LOCAL_IP}"
echo ""
echo "  REMAINING MANUAL STEPS:"
echo ""
echo "  1. On your router admin panel → NAT/PAT (port forwarding), add:"
echo "       80  TCP → ${LOCAL_IP}  (HTTP → HTTPS redirect)"
echo "       443 TCP → ${LOCAL_IP}  (HTTPS)"
echo ""
echo "  2. Wait 1–2 minutes for the Let's Encrypt certificate, then test:"
echo "       curl -v https://whoami.${DUCKDNS_FQDN}"
echo ""
echo "  To add a new app, see: README.md → Adding Apps"
echo "=============================================="
