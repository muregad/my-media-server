# HTPC Streaming Media Stack

A clean, self-hosted media automation and streaming stack built on Docker Compose.
One command initializes a secure configuration, starts the services, and wires every
connection automatically:

- **Prowlarr** — indexer manager (syncs to Sonarr & Radarr)
- **qBittorrent** — BitTorrent client (direct or behind a WireGuard VPN via **Gluetun**)
- **SABnzbd** — Usenet downloader
- **Sonarr / Radarr** — automated TV & movie library management with hardlink imports
- **Bazarr** — automated subtitle downloads (wired to Sonarr & Radarr)
- **Jellyfin** — media streaming server with hardware transcoding (`/dev/dri`)
- **Seerr** — request management for Jellyfin, wired to Sonarr & Radarr

---

## Quick Start

### Requirements
- Linux host with Docker Engine + Compose v2 (`docker compose`)
- `bash`, `curl`, `jq`, and standard coreutils (`sed`, `awk`, `od`)

### Setup
```bash
git clone <your-repo-url> htpc
cd htpc

# 1. Generate .env (mode 0600), auto-detect UID/GID/GPU/TZ and strong ADMIN_PASS
./stack.sh init

# 2. (Optional) Edit .env to toggle services, add VPN/Usenet credentials, or set DATA_DIR
# 3. Start the stack and automatically wire all services
./stack.sh up

# 4. Run the built-in security & health audit
./stack.sh doctor
```

All Web UIs are bound strictly to loopback (`127.0.0.1` and `::1`). View your
generated credentials in `.env` (`ADMIN_USER` / `ADMIN_PASS`).

---

## Architecture & Data Flow

```text
  Local:  http://localhost:<PORT>
  Remote: ssh -L 8096:localhost:8096 user@htpc-host
                          │ loopback only
  ┌──────────┬───────────┬┴──────────┬───────────┬───────────┐
  │ Prowlarr │  Sonarr   │  Radarr   │  Bazarr   │ Jellyfin  │
  │  :9696   │  :8989    │  :7878    │  :6767    │  :8096    │
  └────┬─────┴─────┬─────┴─────┬─────┴───────────┴─────┬─────┘
       │ syncs     │ grabs     │ grabs                 │ read-only
       ▼           ▼           ▼                       ▼
  (indexers)   qBittorrent / SABnzbd             /data/media (:ro)
               ├─ /data/torrents/{tv,movies}
               └─ /data/usenet/{tv,movies}
                        │ hardlink import (zero extra disk space)
                        └────────────────────────► /data/media/{tv,movies}
```

Keeping downloads and the library under the same `DATA_DIR` mount enables instant
**hardlink** imports without duplicating disk space. Jellyfin mounts only
`DATA_DIR/media` read-only (`:ro`).

---

## Commands (`./stack.sh`)

| Command | Description |
| --- | --- |
| `./stack.sh init [--force]` | Create `.env` (`0600`) with host IDs and a random 32-char `ADMIN_PASS` |
| `./stack.sh up` (or `apply`) | Start enabled profiles, remove disabled ones, and run `configure.sh` |
| `./stack.sh down` | Stop and remove all containers |
| `./stack.sh restart` | Recreate enabled services and re-run wiring |
| `./stack.sh configure` | Re-run idempotent service wiring (`configure.sh`) |
| `./stack.sh vpn on\|off\|status` | Switch between `vpn` (Gluetun WireGuard) and `novpn`, persisting the change in `.env` |
| `./stack.sh status` | Show container status and local Web UI URLs |
| `./stack.sh logs [service]` | Tail container logs |
| `./stack.sh update` | Pull latest container images and recreate enabled services |
| `./stack.sh doctor` | Check profiles, compose syntax, loopback bindings, and GPU device |

---

## Services & Ports

| Service | Profile | Host Port (loopback) | Purpose |
| --- | --- | --- | --- |
| `gluetun` | `vpn` | `8080` | WireGuard VPN gateway (network alias `qbittorrent`) |
| `qbittorrent` | `novpn` | `8080` | BitTorrent client (direct) |
| `qbittorrent-vpn` | `vpn` | `8080` | BitTorrent client (routed through Gluetun) |
| `sabnzbd` | `sabnzbd` | `8085` | Usenet downloader |
| `prowlarr` | `prowlarr` | `9696` | Indexer manager |
| `sonarr` | `sonarr` | `8989` | TV automation |
| `radarr` | `radarr` | `7878` | Movie automation |
| `bazarr` | `bazarr` | `6767` | Subtitle automation |
| `jellyfin` | `jellyfin` | `8096` | Media streaming server |
| `seerr` | `seerr` | `5055` | Request management UI |

- Choose **either** `novpn` or `vpn` in `COMPOSE_PROFILES` — never both (`stack.sh` enforces this).
- If your host has no Intel/AMD GPU (`/dev/dri`), remove `devices:` and `group_add:` under `jellyfin` in [docker-compose.yml](docker-compose.yml).

---

## What `configure.sh` Automates

Safe and idempotent to run repeatedly (including after wiping `config/`):

1. **qBittorrent** — sets `ADMIN_USER`/`ADMIN_PASS`, save path `/data/torrents`, incomplete path `/data/torrents/incomplete`, `tv`/`movies` categories, and hardened WebUI flags (CSRF, clickjacking, host header validation, no localhost auth bypass).
2. **SABnzbd** — enables WebUI authentication (`ADMIN_USER`/`ADMIN_PASS`), configures `/data/usenet` paths and `tv`/`movies` categories, sets `host_whitelist`, and adds your Usenet provider if `USENET_*` is filled in `.env`.
3. **Sonarr & Radarr** — configures Forms authentication, adds qBittorrent and SABnzbd download clients (with connection tests), and adds `/data/media/tv` and `/data/media/movies` root folders.
4. **Prowlarr** — configures Forms authentication, tests & adds any optional `PROWLARR_INDEXERS` listed in `.env`, wires Sonarr and Radarr as `fullSync` applications, and triggers an indexer sync.
5. **Bazarr** — configures Form authentication and wires Sonarr (`sonarr:8989`) and Radarr (`radarr:7878`) with their API keys; restarts Bazarr only when `config.yaml` changes.
6. **Jellyfin** — completes the startup wizard with remote access disabled, creates the admin user, and ensures the `TV` and `Movies` libraries point at `/data/media/{tv,movies}`.
7. **Seerr** — signs in to Jellyfin with the admin account, initializes the instance, adds Sonarr and Radarr, enables the `TV` and `Movies` libraries, and sets the application title. If Seerr cannot be reached, it prints the URL to finish the wizard manually.

API keys are always read dynamically from `config/` — never hard-coded.

---

## Remote Access

Because all services bind only to `127.0.0.1` and `::1`, use an SSH tunnel (or a private VPN like Tailscale/WireGuard) to access Jellyfin or management UIs from another device:

```bash
ssh -L 8096:localhost:8096 user@htpc-host
# Open http://localhost:8096 locally
```

---

## Security Design

- **Loopback-only exposure**: no port is published on `0.0.0.0` or `[::]`.
- **Authentication everywhere**: qBittorrent, SABnzbd, Prowlarr, Sonarr, Radarr, Bazarr, Jellyfin, and Seerr all require credentials.
- **No secrets committed to git**: `configure.sh` reads `.env` and `config/` locally, keeps session cookies in temporary files, sends settings over POST bodies, and bypasses ambient HTTP proxies for loopback calls. `.env`, `config/`, and `data/` are gitignored.
- **Container hardening**: all containers run with `no-new-privileges:true` and bounded JSON log rotation (`10m × 3`). Jellyfin mounts only `/data/media:ro`.
- **VPN persistence**: `./stack.sh vpn on|off` updates `COMPOSE_PROFILES` in `.env` so VPN mode is never accidentally reverted on restart.
- **Note on Bazarr**: upstream Bazarr stores its Form password as an MD5 hash inside `config/bazarr/config/config.yaml`. Keep `config/` owner-only (`0700`) and services loopback-only.

---

## Repository Layout

```text
htpc/
├── docker-compose.yml     # Hardened service definitions (YAML anchors + defaults)
├── .env.example           # Template configuration (no secrets, no indexers)
├── .gitignore             # Excludes .env, config/, data/, keys, logs
├── stack.sh               # Unified CLI entrypoint
├── configure.sh           # Idempotent wiring & auth bootstrap (curl + jq)
└── README.md
```
