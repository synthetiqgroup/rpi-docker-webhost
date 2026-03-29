# Raspberry Pi as a Docker Web Platform

Host Docker web apps on a Raspberry Pi with automatic HTTPS — free certificates
via Let's Encrypt, free domain via DuckDNS, reverse proxy via Traefik.

> **Tested on Raspberry Pi 3B+** with Raspberry Pi OS Lite 64-bit. Should work on any RPi 3B or newer running the same OS.

**Designed for coexistence**: runs side-by-side with other services already
installed on the machine, without touching existing iptables rules, cron jobs,
or system configuration.

**Use case:** You self-host web apps on your RPi (dashboards, APIs, personal
tools) and want them accessible from the internet with proper HTTPS — without
paying for a domain or certificate.

## Why Self-Host on a Raspberry Pi?

Because it's free, private, and under your control:

- **No hosting bill** — one-time hardware cost, no monthly fees. A Raspberry Pi draws ~5W.
- **Free HTTPS** — Let's Encrypt wildcard certificate, auto-renewed. No domain purchase needed (DuckDNS is free).
- **No vendor lock-in** — standard Docker containers. Move them anywhere.
- **Full control** — you own the server, the data, the logs. No third-party platform sees your traffic.
- **Home network access** — your apps can reach local devices (NAS, cameras, smart home) directly.
- **Residential IP** — no datacenter IP reputation issues. Services that block cloud IPs work fine.

## Architecture

```mermaid
flowchart LR
    subgraph internet["🌍 Internet"]
        direction TB
        browser["🌐 Browser"]
        api_client["📱 API client"]
    end

    subgraph home["🏠 Home"]
        direction TB
        isp["🌐 ISP Router<br/>NAT: 80/443 TCP → RPi"]

        subgraph rpi["🍓 Raspberry Pi"]
            direction TB
            traefik["⚡ Traefik<br/>(native binary)<br/>reverse proxy + HTTPS"]
            duckdns["🦆 DuckDNS cron<br/>(IP update every 5 min)"]
            firewall["🔒 DOCKER-USER<br/>firewall"]

            subgraph docker["🐳 Docker containers"]
                direction TB
                app1["📦 app1"]
                app2["📦 app2"]
                appN["📦 appN"]
            end

            traefik -->|"proxy"| app1
            traefik -->|"proxy"| app2
            traefik -->|"proxy"| appN
        end

        isp -->|"port forward"| traefik
    end

    browser ==>|"HTTPS :443"| isp
    api_client ==>|"HTTPS :443"| isp
    isp ==>|"🌍 Internet<br/>(home IP)"| web["☁️ Web"]

    style internet fill:#1a1a2e,color:#fff
    style home fill:#162447,color:#fff
    style rpi fill:#1f4068,color:#fff
    style docker fill:#0d1b2a,color:#fff
    style traefik fill:#e43f5a,color:#fff
    style isp fill:#1b1b2f,color:#fff
    style web fill:#0f3460,color:#fff
    style firewall fill:#0f3460,color:#fff
    style duckdns fill:#0f3460,color:#fff
```

**How it works:**

1. The RPi sits at home, connected to your ISP router via ethernet
2. [DuckDNS](https://www.duckdns.org) keeps a public DNS name pointing to your home IP (updated every 5 min)
3. Your ISP router forwards ports 80 and 443 (TCP) to the RPi
4. [Traefik](https://traefik.io) runs as a native binary, auto-discovers Docker containers via labels, and routes traffic by subdomain
5. [Let's Encrypt](https://letsencrypt.org) provides a free wildcard HTTPS certificate (`*.your-name.duckdns.org`), automatically obtained and renewed via DNS challenge
6. Each app runs in its own Docker container with a subdomain: `app1.your-name.duckdns.org`, `app2.your-name.duckdns.org`, etc.

## Prerequisites

| What | Details |
| ------ | --------- |
| **Raspberry Pi** | 3B or newer, with Raspberry Pi OS Lite 64-bit (fresh install) |
| **Network** | RPi connected via ethernet to your ISP router |
| **DuckDNS account** | Free — sign up at [duckdns.org](https://www.duckdns.org), create a subdomain, grab your token |
| **Router access** | Ability to set up port forwarding (NAT/PAT) for ports 80 and 443 |

## Quick Start

```bash
# 1. Clone the repo
git clone https://github.com/synthetiqgroup/rpi-docker-webhost.git
cd rpi-docker-webhost

# 2. Edit the configuration section at the top of the script
#    → Set your DuckDNS token, subdomain, and email
nano setup.sh

# 3. Run it (must be root, must be bash)
sudo bash setup.sh
```

The script is fully unattended — zero interactive prompts. It will:

- Install Docker (if not present)
- Create a `platform` user (dedicated, no password login)
- Configure DuckDNS dynamic DNS
- Install Traefik v3 as a native binary with systemd
- Set up automatic HTTPS via Let's Encrypt (DNS challenge, wildcard cert)
- Lock down Docker containers with DOCKER-USER firewall rules
- Configure fail2ban for Traefik (4xx rate limiting)
- Configure Docker log rotation
- Deploy a test app (`whoami`)

## After the Script

Two manual steps remain (the script reminds you):

1. **Router port forwarding** — forward ports to the RPi's local IP:
   - `80 TCP` → RPi (HTTP — auto-redirects to HTTPS)
   - `443 TCP` → RPi (HTTPS)
   - *(router admin is often at `192.168.1.1` or `192.168.0.1` — check your router's docs)*

2. **Wait for certificate** — Let's Encrypt needs 1–2 minutes to issue the certificate via DNS challenge. Then test:

   ```bash
   curl -v https://whoami.your-subdomain.duckdns.org
   ```

## Adding Apps

Each app lives in `/home/platform/apps/<app-name>/` with a `docker-compose.yml`:

```yaml
services:
  myapp:
    image: your-image:latest
    container_name: myapp
    restart: unless-stopped
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.myapp.rule=Host(`myapp.your-subdomain.duckdns.org`)"
      - "traefik.http.routers.myapp.entrypoints=websecure"
    networks:
      - proxy

networks:
  proxy:
    external: true
```

Then deploy:

```bash
sudo bash manage.sh deploy myapp
```

**Key points:**

- `traefik.enable=true` — tells Traefik to route traffic to this container
- `Host(...)` — the subdomain for this app (must be `*.your-subdomain.duckdns.org`)
- `entrypoints=websecure` — HTTPS only (HTTP auto-redirects)
- `networks: proxy` — shared network so Traefik can reach the container
- No need for `tls.certresolver` — wildcard cert is set globally in Traefik config
- No need to publish ports — Traefik connects via the Docker network
- Adding an app does NOT trigger a new certificate request

If the container listens on a port other than 80, add:

```yaml
labels:
  - "traefik.http.services.myapp.loadbalancer.server.port=3000"
```

## Managing the Platform

After setup, use `manage.sh` to manage your platform from the command line:

```bash
# Health check: services, network, apps, disk
sudo bash manage.sh status

# List running apps
sudo bash manage.sh list

# Deploy / stop / destroy an app
sudo bash manage.sh deploy myapp
sudo bash manage.sh stop myapp
sudo bash manage.sh destroy myapp

# View logs (traefik, duckdns, firewall, fail2ban, or a container name)
sudo bash manage.sh logs traefik
sudo bash manage.sh logs myapp

# Restart Traefik
sudo bash manage.sh restart

# Show Let's Encrypt certificate info
sudo bash manage.sh cert

# Test DuckDNS manually
sudo bash manage.sh duckdns-test

# Replace the DuckDNS token and verify it works
sudo bash manage.sh duckdns-token a1b2c3d4-e5f6-7890-abcd-ef1234567890
```

Aliases: `ls` for `list`, `rm` or `del` for `destroy`.

## What the Script Does

| Step | Description |
| ------ | ------------- |
| 1 | Install Docker (if not present) |
| 2 | Create dedicated `platform` user (Docker group, no password login) |
| 3 | Configure DuckDNS (update script + optional cron every 5 min) |
| 4 | Download Traefik v3 binary for ARM64 |
| 5 | Create Traefik config (HTTPS, Let's Encrypt wildcard cert, Docker auto-discovery) |
| 6 | Install systemd services (Traefik + Docker firewall) |
| 7 | Create shared Docker network (`proxy`) |
| 8 | Apply DOCKER-USER firewall rules (LAN access only, drop internet → container) |
| 9 | Start Traefik + deploy test app (`whoami`) |
| 10 | Configure fail2ban for Traefik (4xx filter, progressive banning) |
| 11 | Configure Docker log rotation (`daemon.json`, merged with existing config) |

Every step is **idempotent** — the script checks existing state before acting and never overwrites configuration already in place. Safe to re-run.

> All configuration is in the top section of `setup.sh` — see the inline comments for details.

## DuckDNS Domain Strategy

DuckDNS free accounts are limited to **5 domains**. Instead of using one domain per app (which would exhaust the limit quickly), this project uses a **single domain with wildcard subdomains**:

```text
your-name.duckdns.org              ← base domain (1 of your 5 DuckDNS slots)
├── app1.your-name.duckdns.org       ← wildcard DNS, no extra slot needed
├── app2.your-name.duckdns.org       ← wildcard DNS, no extra slot needed
└── appN.your-name.duckdns.org       ← unlimited apps, same slot
```

All `*.your-name.duckdns.org` subdomains resolve automatically to the same IP. Only the base domain needs an IP update (one cron job). One wildcard Let's Encrypt certificate covers everything.

DuckDNS wildcard only covers **one level** of subdomain. `dev.app1.your-name.duckdns.org` (two levels) will **not** resolve. Use flat naming instead:

| Environment | Subdomain |
| ------------- | ---------- |
| Production | `app1.your-name.duckdns.org` |
| Dev | `app1-dev.your-name.duckdns.org` |
| Staging | `app1-staging.your-name.duckdns.org` |

## Coexistence with Other Services

This project is designed to run alongside other services already installed on
the machine without interfering.

**What this script touches:**

| Component | Scope |
| ----------- | ------- |
| User `platform` | New user, no overlap with existing users |
| Docker | Installs if not present; creates `proxy` network |
| `/usr/local/bin/traefik` | Traefik binary |
| Systemd | `traefik.service` + `docker-firewall.service` |
| Cron | DuckDNS update under `platform` user only (optional) |
| iptables | **DOCKER-USER chain only** — no other chains modified |
| Ports | 80/TCP + 443/TCP (via Traefik) |

**What this script does NOT touch:**

- iptables INPUT, OUTPUT, FORWARD chains
- Existing cron jobs (root or other users)
- sysctl settings (IP forwarding, etc.)
- logrotate / journald configuration
- Any existing Docker containers or networks

If another service on this machine already updates **the same DuckDNS domain**, set `DUCKDNS_CRON=false` in `setup.sh`. If you use a **different DuckDNS domain** for this platform, leave `DUCKDNS_CRON=true`.

## Security

### DOCKER-USER firewall

Docker bypasses iptables INPUT rules for container-bound traffic. The [`DOCKER-USER` chain](https://docs.docker.com/network/packet-filtering-firewalls/#docker-on-a-router) is the official hook point for user-defined rules.

This script configures it to:

- **Allow** return traffic (established/related connections)
- **Allow** LAN access (auto-detected subnet)
- **Drop everything else** — if a container accidentally publishes a port, it is NOT reachable from the internet

Web traffic flows through Traefik (native binary → Docker socket → container), not DOCKER-USER. So apps work normally.

### fail2ban

Protects Traefik against brute-force and scanning by banning IPs with repeated 4xx errors. Progressive banning up to 24h. Uses drop-in files only — existing fail2ban configuration is untouched.

### Traefik dashboard

Bound to `127.0.0.1:8080` — not accessible from the network. Use SSH tunnel:

```bash
ssh -L 8080:127.0.0.1:8080 user@your-rpi-ip
# Then open http://localhost:8080 in your browser
```

### Recommendations

These are NOT applied by the script (your existing setup may already handle them):

- **SSH**: disable password auth, use key-based only
- **iptables INPUT**: restrict incoming traffic to what you need
- **Automatic updates**: `unattended-upgrades` for security patches

## Performance

Traefik runs as a native binary — no container overhead. Typical memory usage: ~30–50 MB for Traefik + ~5 MB per proxied container.

The bottleneck is usually your **ISP upload speed**, not the RPi.

## File Locations

| File | Purpose |
| ------ | --------- |
| `/home/platform/.env` | DuckDNS token, domain, platform config |
| `/home/platform/traefik/traefik.yml` | Traefik static configuration |
| `/home/platform/traefik/acme.json` | Let's Encrypt certificates (chmod 600) |
| `/home/platform/scripts/duckdns-update.sh` | DuckDNS IP update script |
| `/home/platform/scripts/docker-firewall.sh` | DOCKER-USER iptables rules |
| `/home/platform/apps/` | App directories (one docker-compose per app) |
| `/home/platform/logs/` | DuckDNS logs |
| `/usr/local/bin/traefik` | Traefik binary |
| `/etc/systemd/system/traefik.service` | Traefik systemd unit |
| `/etc/systemd/system/docker-firewall.service` | Firewall systemd unit |

## Troubleshooting

| Problem | Cause | Fix |
| ------- | ----- | --- |
| `syntax error near unexpected token (` | Script was run with `sh` instead of `bash` | Use `sudo bash setup.sh` — arrays require bash |
| Port 80 or 443 already in use | Another web server running | Stop the conflicting service before running setup |
| DuckDNS returns `KO` | Wrong token or subdomain | Double-check at [duckdns.org](https://www.duckdns.org), update in `setup.sh`, re-run |
| Certificate not issued after 5 min | DNS propagation or rate limit | Check `sudo bash manage.sh logs traefik` for ACME errors |
| Traefik can't access Docker socket | User not in docker group | `sudo usermod -aG docker platform` then restart Traefik |
| App not routed by Traefik | Missing labels or wrong network | Check labels in `docker-compose.yml`, ensure `networks: proxy` |
| Container accessible from internet on a published port | DOCKER-USER rules not applied | `sudo systemctl restart docker-firewall` |
| Dashboard not accessible | Bound to localhost | Use SSH tunnel: `ssh -L 8080:127.0.0.1:8080 user@rpi` |
| Staging certificate (not trusted) | `caServer` set to staging URL | Remove `caServer` from `traefik.yml`, delete `acme.json`, restart Traefik |

## Disclaimer

This project is provided for **educational and legitimate personal use only**. You are solely responsible for how you use it and for securing your network. Make sure you comply with the laws and regulations of your country. The author assumes no liability for misuse.

## License

MIT
