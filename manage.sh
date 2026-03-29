#!/bin/bash
# =============================================================================
# manage.sh — Manage the Docker platform (Traefik, apps, DuckDNS)
#
# Usage: sudo bash manage.sh <command> [args]
#
# Commands:
#   status               Health check (services, network, apps, disk)
#   list                 List running app containers
#   start <app>          Start app from ~/apps/<app>/ (docker compose up -d)
#   stop <app>           Stop app (keeps volumes, images, app folder)
#   destroy <app>        Remove app completely (volumes, images, app folder)
#   logs [service]       View logs (traefik | duckdns | firewall | fail2ban | <container>)
#   restart              Restart Traefik
#   cert                 Show Let's Encrypt certificate info
#   duckdns-test         Test DuckDNS update manually
#   duckdns-token <t>    Replace the DuckDNS token and verify it works
#
# Aliases: ls → list
# =============================================================================

set -e

# --- Load configuration ---

# Find the platform .env file by scanning /home/*/
PLATFORM_ENV=""
for CANDIDATE in /home/*/.env; do
    if [[ -f "${CANDIDATE}" ]] && grep -q '^DUCKDNS_FQDN=' "${CANDIDATE}" 2>/dev/null; then
        PLATFORM_ENV="${CANDIDATE}"
        break
    fi
done

if [[ -z "${PLATFORM_ENV}" ]]; then
    echo "Error: platform .env not found. Run setup.sh first."
    exit 1
fi

# shellcheck source=/dev/null
source "${PLATFORM_ENV}"
PLATFORM_HOME="/home/${PLATFORM_USER}"

# --- Commands ---

cmd_status() {
    echo "=============================================="
    echo "  Platform Status"
    echo "=============================================="
    echo ""

    # Services
    echo "  Services:"
    printf "    %-22s %s\n" "traefik:" "$(systemctl is-active traefik 2>/dev/null || echo 'not installed')"
    printf "    %-22s %s\n" "docker:" "$(systemctl is-active docker 2>/dev/null || echo 'not installed')"
    printf "    %-22s %s\n" "docker-firewall:" "$(systemctl is-active docker-firewall 2>/dev/null || echo 'not installed')"
    printf "    %-22s %s\n" "fail2ban:" "$(systemctl is-active fail2ban 2>/dev/null || echo 'not installed')"
    echo ""

    # Network
    echo "  Network:"
    printf "    %-22s %s\n" "Public IP:" "$(curl -s --max-time 5 https://api.ipify.org || echo 'unreachable')"
    printf "    %-22s %s\n" "Local IP:" "$(hostname -I | awk '{print $1}')"
    printf "    %-22s %s\n" "DuckDNS domain:" "${DUCKDNS_FQDN}"

    # DNS resolution
    if command -v dig &>/dev/null; then
        RESOLVED_IP=$(dig +short "${DUCKDNS_FQDN}" 2>/dev/null | head -1)
        if [[ -n "${RESOLVED_IP}" ]]; then
            printf "    %-22s %s\n" "DNS resolves to:" "${RESOLVED_IP}"
        else
            printf "    %-22s %s\n" "DNS resolves to:" "(resolution failed)"
        fi
    elif command -v nslookup &>/dev/null; then
        RESOLVED_IP=$(nslookup "${DUCKDNS_FQDN}" 2>/dev/null | awk '/^Address: / { print $2 }' | tail -1)
        printf "    %-22s %s\n" "DNS resolves to:" "${RESOLVED_IP:-'(resolution failed)'}"
    fi
    echo ""

    # DuckDNS cron
    echo "  DuckDNS:"
    if crontab -u "${PLATFORM_USER}" -l 2>/dev/null | grep -q "duckdns-update.sh"; then
        printf "    %-22s %s\n" "Cron:" "active (every 5 min as ${PLATFORM_USER})"
    else
        printf "    %-22s %s\n" "Cron:" "not configured (external update assumed)"
    fi

    if [[ -f "${PLATFORM_HOME}/logs/duckdns.log" ]]; then
        LAST_UPDATE=$(tail -1 "${PLATFORM_HOME}/logs/duckdns.log" 2>/dev/null)
        printf "    %-22s %s\n" "Last update:" "${LAST_UPDATE}"
    fi
    echo ""

    # Firewall
    echo "  Firewall:"
    DOCKER_USER_RULES=$(iptables -L DOCKER-USER --line-numbers -n 2>/dev/null | tail -n +3 | wc -l)
    printf "    %-22s %s\n" "DOCKER-USER rules:" "${DOCKER_USER_RULES} rules loaded"
    echo ""

    # Running apps
    echo "  Running apps:"
    APPS=$(docker ps --filter "label=traefik.enable=true" --format "    {{.Names}}  ({{.Status}})" 2>/dev/null)
    if [[ -n "${APPS}" ]]; then
        echo "${APPS}"
    else
        echo "    (none)"
    fi
    echo ""

    # Disk
    echo "  Disk:"
    printf "    %-22s %s\n" "System:" "$(df -h / | awk 'NR==2 {print $3 "/" $2 " (" $5 " used)"}')"
    DOCKER_DISK=$(docker system df --format '{{.Type}}: {{.Size}}' 2>/dev/null | tr '\n' ', ' | sed 's/, $//')
    if [[ -n "${DOCKER_DISK}" ]]; then
        printf "    %-22s %s\n" "Docker:" "${DOCKER_DISK}"
    fi

    echo ""
    echo "=============================================="
}

cmd_list() {
    echo "Running app containers:"
    echo ""
    docker ps --filter "label=traefik.enable=true" \
        --format "table {{.Names}}\t{{.Status}}\t{{.Image}}" 2>/dev/null

    # Check if empty
    COUNT=$(docker ps --filter "label=traefik.enable=true" --format "{{.Names}}" 2>/dev/null | wc -l)
    if [[ "${COUNT}" -eq 0 ]]; then
        echo "  (no apps running)"
    fi
}

cmd_deploy() {
    local APP_NAME="$1"
    if [[ -z "${APP_NAME}" ]]; then
        echo "Usage: manage.sh deploy <app-name>"
        echo ""
        echo "Available apps in ${PLATFORM_HOME}/apps/:"
        for DIR in "${PLATFORM_HOME}"/apps/*/; do
            if [[ -f "${DIR}docker-compose.yml" ]]; then
                echo "  $(basename "${DIR}")"
            fi
        done
        exit 1
    fi

    local APP_DIR="${PLATFORM_HOME}/apps/${APP_NAME}"
    if [[ ! -f "${APP_DIR}/docker-compose.yml" ]]; then
        echo "Error: ${APP_DIR}/docker-compose.yml not found"
        echo "Create the docker-compose.yml first, then deploy."
        exit 1
    fi

    echo "Deploying ${APP_NAME}..."
    sudo -u "${PLATFORM_USER}" docker compose -f "${APP_DIR}/docker-compose.yml" up -d
    echo "✓ ${APP_NAME} deployed"
}

cmd_stop() {
    local APP_NAME="$1"
    if [[ -z "${APP_NAME}" ]]; then
        echo "Usage: manage.sh stop <app-name>"
        exit 1
    fi

    local APP_DIR="${PLATFORM_HOME}/apps/${APP_NAME}"
    if [[ ! -f "${APP_DIR}/docker-compose.yml" ]]; then
        echo "Error: ${APP_DIR}/docker-compose.yml not found"
        exit 1
    fi

    echo "Stopping ${APP_NAME}..."
    sudo -u "${PLATFORM_USER}" docker compose -f "${APP_DIR}/docker-compose.yml" down
    echo "✓ ${APP_NAME} stopped (volumes and images kept)"
}

cmd_undeploy() {
    local APP_NAME="$1"
    if [[ -z "${APP_NAME}" ]]; then
        echo "Usage: manage.sh destroy <app-name>"
        exit 1
    fi

    local APP_DIR="${PLATFORM_HOME}/apps/${APP_NAME}"
    if [[ ! -f "${APP_DIR}/docker-compose.yml" ]]; then
        echo "Error: ${APP_DIR}/docker-compose.yml not found"
        exit 1
    fi

    echo "Destroying ${APP_NAME} (containers, volumes, images)..."
    sudo -u "${PLATFORM_USER}" docker compose -f "${APP_DIR}/docker-compose.yml" down -v --rmi all
    echo "✓ ${APP_NAME} destroyed (containers, volumes, images removed)"
    echo ""
    echo "  App folder kept: ${APP_DIR}"
    echo -n "  Delete app folder too? [y/N] "
    read -r REPLY
    if [[ "${REPLY}" =~ ^[Yy]$ ]]; then
        rm -rf "${APP_DIR}"
        echo "  ✓ ${APP_DIR} deleted"
    fi
}

cmd_logs() {
    local SERVICE="${1:-traefik}"
    case "${SERVICE}" in
        traefik)
            journalctl -u traefik -f --no-pager
            ;;
        duckdns)
            if [[ -f "${PLATFORM_HOME}/logs/duckdns.log" ]]; then
                tail -f "${PLATFORM_HOME}/logs/duckdns.log"
            else
                echo "No DuckDNS log found at ${PLATFORM_HOME}/logs/duckdns.log"
                echo "DuckDNS cron may not be configured (DUCKDNS_CRON=false)"
            fi
            ;;
        firewall)
            journalctl -u docker-firewall --no-pager -n 50
            ;;
        fail2ban)
            journalctl -u fail2ban -f --no-pager
            ;;
        *)
            # Try as a Docker container name
            if docker ps -a --format '{{.Names}}' | grep -q "^${SERVICE}$"; then
                docker logs -f "${SERVICE}"
            else
                echo "Unknown service: ${SERVICE}"
                echo ""
                echo "Options: traefik, duckdns, firewall, fail2ban, or a container name"
                echo ""
                echo "Running containers:"
                docker ps --format "  {{.Names}}" 2>/dev/null || echo "  (none)"
                exit 1
            fi
            ;;
    esac
}

cmd_restart() {
    echo "Restarting Traefik..."
    systemctl restart traefik
    sleep 2

    if systemctl is-active --quiet traefik; then
        echo "✓ Traefik restarted successfully"
    else
        echo "⚠ Traefik failed to restart:"
        journalctl -u traefik -n 20 --no-pager
    fi
}

cmd_cert() {
    local ACME_FILE="${PLATFORM_HOME}/traefik/acme.json"
    if [[ ! -f "${ACME_FILE}" ]]; then
        echo "No acme.json found at ${ACME_FILE}"
        exit 1
    fi

    local FILE_SIZE
    FILE_SIZE=$(stat -c%s "${ACME_FILE}" 2>/dev/null || stat -f%z "${ACME_FILE}" 2>/dev/null)
    if [[ "${FILE_SIZE}" -le 2 ]]; then
        echo "acme.json is empty — no certificates issued yet."
        echo "Make sure port forwarding is configured and wait 1–2 minutes."
        exit 0
    fi

    echo "Certificates in acme.json:"
    echo ""

    python3 -c "
import json, sys
try:
    with open('${ACME_FILE}') as f:
        data = json.load(f)
    for resolver, info in data.items():
        certs = info.get('Certificates', []) or []
        if not certs:
            print(f'  {resolver}: no certificates yet')
            continue
        for cert in certs:
            domain = cert.get('domain', {}).get('main', 'unknown')
            sans = cert.get('domain', {}).get('sans', [])
            print(f'  {resolver}:')
            print(f'    Main: {domain}')
            if sans:
                print(f'    SANs: {\", \".join(sans)}')
except Exception as e:
    print(f'  Error parsing acme.json: {e}')
" 2>/dev/null || echo "  (install python3 to parse certificate details)"
}

cmd_duckdns_test() {
    echo "Testing DuckDNS update..."
    sudo -u "${PLATFORM_USER}" "${PLATFORM_HOME}/scripts/duckdns-update.sh"
}

cmd_duckdns_token() {
    local NEW_TOKEN="$1"
    if [[ -z "${NEW_TOKEN}" ]]; then
        echo "Usage: manage.sh duckdns-token <new-token>"
        exit 1
    fi

    # Format check — DuckDNS tokens are UUID hex strings
    if [[ ! "${NEW_TOKEN}" =~ ^[a-f0-9-]+$ ]]; then
        echo "Error: token doesn't look like a valid DuckDNS UUID"
        echo "Expected format: a1b2c3d4-e5f6-7890-abcd-ef1234567890"
        exit 1
    fi

    # Update .env file
    sed -i "s/^DUCKDNS_TOKEN=.*/DUCKDNS_TOKEN=${NEW_TOKEN}/" "${PLATFORM_HOME}/.env"
    echo "✓ Token updated in ${PLATFORM_HOME}/.env"

    # Restart Traefik to pick up new token (used for DNS challenge)
    systemctl restart traefik
    echo "✓ Traefik restarted"

    # Test DuckDNS with new token
    echo ""
    cmd_duckdns_test
}

# --- Main ---

CMD="${1:-}"
shift 2>/dev/null || true

case "${CMD}" in
    status)         cmd_status ;;
    list|ls)        cmd_list ;;
    start)          cmd_deploy "$@" ;;
    stop)            cmd_stop "$@" ;;
    destroy)         cmd_undeploy "$@" ;;
    logs)           cmd_logs "$@" ;;
    restart)        cmd_restart ;;
    cert)           cmd_cert ;;
    duckdns-test)   cmd_duckdns_test ;;
    duckdns-token)  cmd_duckdns_token "$@" ;;
    *)
        echo "Usage: sudo bash manage.sh <command>"
        echo ""
        echo "Commands:"
        echo "  status               Health check (services, network, apps)"
        echo "  list                 List running app containers"
        echo "  start <app>          Start app from ~/apps/<app>/"
        echo "  stop <app>           Stop app (keeps data)"
        echo "  destroy <app>        Remove app completely (cleanup all)"
        echo "  logs [service]       View logs (traefik|duckdns|firewall|fail2ban|<container>)"
        echo "  restart              Restart Traefik"
        echo "  cert                 Show certificate info"
        echo "  duckdns-test         Test DuckDNS update"
        echo "  duckdns-token <t>    Replace the DuckDNS token and verify it works"
        echo ""
        echo "Aliases: ls → list"
        [[ -z "${CMD}" ]] && exit 0 || exit 1
        ;;
esac
