# Docker Stacks & Configuration Guide

All services are split into five Compose stacks under [`stacks/`](../stacks/). Deploy `networking` first (creates `proxy`) and `observability` before `homepage` (creates `monitoring`).

---

## 1. Networking Stack (`stacks/networking/`)

Files: [`docker-compose.yml`](../stacks/networking/docker-compose.yml), [`Dockerfile`](../stacks/networking/Dockerfile), [`Caddyfile`](../stacks/networking/Caddyfile).

| Container | Image | Network Mode | Role & Key Details |
| --- | --- | --- | --- |
| `caddy` | Custom build (`xcaddy` + `caddy-dns/cloudflare`) | `proxy` (ports `80`, `443/tcp+udp`) | Wildcard TLS (`nialls.world`, `*.nialls.world`) via Cloudflare DNS-01 and reverse proxy to all web services. Persists certs in `/opt/appdata/caddy/`. |
| `pihole` | `pihole/pihole:latest` | `host` (`NET_ADMIN`) | DNS (upstreams `1.1.1.1;9.9.9.9`), wildcard `address=/nialls.world/192.168.0.6`, DHCP (`192.168.0.10–254`), static lease for Samsung TV (`192.168.0.50` / `tizentube`), web UI on `:8080`. |
| `cloudflared` | `cloudflare/cloudflared:latest` | `host` | Runs Cloudflare Tunnel (`tunnel run`), with host-network reachability (including `localhost:22` for SSH). |

---

## 2. Media & Audio Stack (`stacks/media/`)

File: [`docker-compose.yaml`](../stacks/media/docker-compose.yaml).

### Video, IPTV & Automated Media Pipeline

```mermaid
flowchart LR
    User["User at requests.nialls.world"] --> Seerr["Seerr"]
    Seerr --> Sonarr["Sonarr (TV)"]
    Seerr --> Radarr["Radarr (Movies)"]
    Prowlarr["Prowlarr (Indexers)"] --> Sonarr
    Prowlarr --> Radarr
    Sonarr --> SAB["SABnzbd (Usenet)"]
    Radarr --> SAB
    SAB -->|"/mnt/media12tb/usenet"| Disk[("12 TB Media Drive")]
    Sonarr -->|"Atomic move/hardlink"| Disk
    Radarr -->|"Atomic move/hardlink"| Disk
    Disk -->|"/mnt/media12tb/media"| Jellyfin["Jellyfin (iGPU + 8 GB tmpfs)"]
    Jellyfin --> Clients["TVs, Phones, Browsers"]
```

| Container | Image | Key Volumes / Devices | Role & Notes |
| --- | --- | --- | --- |
| `jellyfin` | `jellyfin/jellyfin:latest` | `/opt/appdata/jellyfin/{config,cache}`, `/mnt/media12tb/media:/data/media`, `/mnt/jellyfin-transcodes:/transcodes`, `/dev/dri/renderD128` | Media streaming server running as `1000:1000` with `group_add: "992"` (`render` group) for Intel Quick Sync hardware transcoding. |
| `seerr` | `ghcr.io/seerr-team/seerr:latest` | `/opt/appdata/seerr:/app/config` | Request portal (`requests.nialls.world`) wired into Sonarr, Radarr, and Jellyfin (`user: 1000:1000`, `init: true`). |
| `sabnzbd` | `lscr.io/linuxserver/sabnzbd:latest` | `/opt/appdata/sabnzbd:/config`, `/mnt/media12tb/usenet:/data/usenet` | Usenet downloader. |
| `prowlarr` | `lscr.io/linuxserver/prowlarr:latest` | `/opt/appdata/prowlarr:/config` | Indexer aggregator syncing automatically to Sonarr and Radarr. |
| `sonarr` | `lscr.io/linuxserver/sonarr:latest` | `/opt/appdata/sonarr:/config`, `/mnt/media12tb:/data` | TV show automation. Mounts `/mnt/media12tb` as `/data` for atomic moves. |
| `radarr` | `lscr.io/linuxserver/radarr:latest` | `/opt/appdata/radarr:/config`, `/mnt/media12tb:/data` | Movie automation. Mounts `/mnt/media12tb` as `/data` for atomic moves. |
| `dispatcharr` | `ghcr.io/dispatcharr/dispatcharr:latest` | `/opt/appdata/dispatcharr:/data`, `/dev/dri/renderD128` | All-in-one (`DISPATCHARR_ENV=aio`) IPTV proxy with Intel iGPU passthrough; Caddy proxies with `flush_interval -1`. |

### Headless Audio & Spotify Connect

| Container | Image | Network & Devices | Role & Notes |
| --- | --- | --- | --- |
| `music-assistant` | `ghcr.io/music-assistant/server:latest` | `host` · `/opt/appdata/music-assistant:/data` | Music server & Spotify Connect (Soloist plugin) controller. Web UI exposed via Caddy at `music.nialls.world` (`192.168.0.6:8095`). |
| `ma-local-audio` | `ghcr.io/music-assistant/local-audio-addon:latest` | `host` · `/dev/snd:/dev/snd` | Sendspin local audio player exposing the ThinkCentre's 3.5mm ALSA output (`SENDSPIN_OUTPUT=plughw:0,0`) as **Living Room Speakers** (`SENDSPIN_ALLOW_UNPAIRED=true`). |

---

## 3. Observability Stack (`stacks/observability/`)

Files: [`docker-compose.yml`](../stacks/observability/docker-compose.yml), [`prometheus.yml`](../stacks/observability/prometheus.yml), [`alert_rules.yml`](../stacks/observability/alert_rules.yml), [`grafana/provisioning/datasources/prometheus.yml`](../stacks/observability/grafana/provisioning/datasources/prometheus.yml).

| Container | Image | Role & Key Details |
| --- | --- | --- |
| `node-exporter` | `prom/node-exporter:latest` | Host-networked (`pid: host`, `/:/rootfs:ro,rslave`) metrics exporter with `--collector.systemd` and `--collector.processes`. Sees `/mnt/media12tb` and `/mnt/jellyfin-transcodes`. |
| `cadvisor` | `ghcr.io/google/cadvisor:latest` | Privileged container metrics collector (Docker-only, 10–15s housekeeping, high-cardinality metrics disabled). |
| `prometheus` | `prom/prometheus:latest` | Scrapes itself, `node-exporter` (`host.docker.internal:9100`), and `cadvisor` (`cadvisor:8080`) every `15s`. 30-day / 5 GB TSDB retention, lifecycle API enabled (`--web.enable-lifecycle`). |
| `alertmanager` | `prom/alertmanager:latest` | Routes firing/resolved alerts to two Discord webhooks (`discord-warn` and `discord-severe`). Configured via gitignored `alertmanager.yml`. |
| `grafana` | `grafana/grafana:latest` | Visualisation UI at `grafana.nialls.world` with Prometheus auto-provisioned as the default datasource. Includes the custom **Media Stats** dashboard (see [Engineering Notes](engineering-notes.md#2-grafana-media-stats-dashboard)). |

### Alert Rules (`alert_rules.yml`)

Alerts are routed by severity:
- **`warning` → `discord-warn`** (`group_wait: 30s`, `repeat_interval: 4h`, resolved notifications enabled)
- **`severe` → `discord-severe`** (`group_wait: 10s`, `repeat_interval: 1h`, resolved notifications enabled)

| Alert | Severity | Trigger Condition | For |
| --- | --- | --- | --- |
| `TargetDown` | `severe` | Any Prometheus scrape target unreachable (`up == 0`) | `2m` |
| `MediaDriveUnmounted` | `severe` | `/mnt/media12tb` absent while `node-exporter` is up (USB disconnect) | `1m` |
| `MediaDiskSpaceWarning` | `warning` | `/mnt/media12tb` `< 10%` free (~1.1 TB; inhibited by severe) | `5m` |
| `MediaDiskSpaceSevere` | `severe` | `/mnt/media12tb` `< 5%` free (~550 GB) | `2m` |
| `FilesystemReadOnly` | `severe` | `/` or `/mnt/media12tb` remounted read-only | `1m` |
| `SystemdUnitFailed` | `warning` | Any host systemd service or mount in `failed` state (including `homelab-backup.service`) | `2m` |
| `DiskSpaceWarning` | `warning` | Root filesystem `/` `< 20%` free (inhibited by severe) | `5m` |
| `DiskSpaceSevere` | `severe` | Root filesystem `/` `< 10%` free | `2m` |
| `HighMemoryUsage` | `warning` | Host RAM utilisation `> 90%` | `5m` |
| `HighCPUUsage` | `warning` | 5m average CPU usage `> 90%` (`rate`) | `5m` |
| `HighCPUTemp` | `severe` | Any `node_hwmon_temp_celsius` sensor `> 85°C` | `2m` |

---

## 4. Homepage Stack (`stacks/homepage/`)

Files: [`docker-compose.yml`](../stacks/homepage/docker-compose.yml), [`config/`](../stacks/homepage/config/), [`images/forest_stairs.jpg`](../stacks/homepage/images/forest_stairs.jpg).

- **`homepage`** (`ghcr.io/gethomepage/homepage:latest`): Dashboard served at `nialls.world` and `home.nialls.world`.
  - **Styling**: Custom **Everforest Dark Medium** palette ([`custom.css`](../stacks/homepage/config/custom.css)) layered over a darkened, softly blurred forest backdrop (`forest_stairs.jpg`) with frosted-glass cards (`cardBlur: md`).
  - **Top Widgets** ([`widgets.yaml`](../stacks/homepage/config/widgets.yaml)): Live ThinkCentre CPU/RAM/disk usage and 24-hour `Europe/Dublin` clock.
  - **Service Cards** ([`services.yaml`](../stacks/homepage/config/services.yaml)): Live status dots, per-container CPU/RAM stats, and native API widgets across three groups:
    - *Media*: Jellyfin (now playing + library counts), Seerr, Sonarr, Radarr, Prowlarr, SABnzbd.
    - *Observability*: Grafana, Prometheus (scrape targets up/down), Alertmanager (PromQL queries for firing alert count and max CPU temp).
    - *Networking*: Pi-hole (v6 API via `http://192.168.0.6:8080`), Caddy.
    - *Security*: Vaultwarden.
- **`dockerproxy`** (`ghcr.io/tecnativa/docker-socket-proxy:latest`): Mounts `/var/run/docker.sock:ro` and allows read-only container inspection (`CONTAINERS=1`, `POST=0`) over the `internal: true` `socket-proxy` network (referenced in [`docker.yaml`](../stacks/homepage/config/docker.yaml)).

---

## 5. Vaultwarden Stack (`stacks/vaultwarden/`)

Files: [`docker-compose.yml`](../stacks/vaultwarden/docker-compose.yml), [`.env.example`](../stacks/vaultwarden/.env.example).

| Container | Image | Key Volumes / Settings | Role & Notes |
| --- | --- | --- | --- |
| `vaultwarden` | `vaultwarden/server:latest` | `/opt/appdata/vaultwarden:/data`, `user: 1000:1000`, `ROCKET_PORT=8080`, `no-new-privileges:true` | Self-hosted Bitwarden-compatible password manager served at `vault.nialls.world` via Caddy (LAN & Tailscale only). `SIGNUPS_ALLOWED=false`, `SHOW_PASSWORD_HINT=false`, and `/admin` UI enabled via Argon2id `ADMIN_TOKEN` in `.env`. SQLite database (`db.sqlite3`) is hot-backed up nightly by `homelab-backup.sh`. |

---

## Secrets & Gitignored Configuration

Sensitive files are excluded via [`.gitignore`](../.gitignore) (`*.env`) and [`stacks/observability/.gitignore`](../stacks/observability/.gitignore) (`alertmanager.yml`). When bootstrapping on a new host, create the following files before running `docker compose up -d`:

### `stacks/networking/.env`
```env
CF_API_TOKEN=<Cloudflare API token with Zone:DNS:Edit for nialls.world>
PIHOLE_PASSWORD=<Pi-hole v6 admin password>
CLOUDFLARE_TUNNEL_TOKEN=<Cloudflare Zero Trust tunnel token>
```

### `stacks/homepage/.env`
```env
HOMEPAGE_VAR_JELLYFIN_KEY=<Jellyfin API key>
HOMEPAGE_VAR_SEERR_KEY=<Seerr API key>
HOMEPAGE_VAR_SONARR_KEY=<Sonarr API key>
HOMEPAGE_VAR_RADARR_KEY=<Radarr API key>
HOMEPAGE_VAR_PROWLARR_KEY=<Prowlarr API key>
HOMEPAGE_VAR_SABNZBD_KEY=<SABnzbd API key>
HOMEPAGE_VAR_GRAFANA_USER=<Grafana username>
HOMEPAGE_VAR_GRAFANA_PASS=<Grafana password>
HOMEPAGE_VAR_PIHOLE_KEY=<Pi-hole v6 password/API key>
```

### `stacks/observability/alertmanager.yml`
Copy [`stacks/observability/alertmanager.yml.example`](../stacks/observability/alertmanager.yml.example) to `stacks/observability/alertmanager.yml` and fill in your two Discord webhook URLs (includes `inhibit_rules` so `severe` disk alerts suppress `warning` alerts in the same `alert_group`).

### `stacks/vaultwarden/.env`
Copy [`stacks/vaultwarden/.env.example`](../stacks/vaultwarden/.env.example) to `stacks/vaultwarden/.env` and set an Argon2id PHC hash generated with `docker run --rm -it vaultwarden/server:latest /vaultwarden hash` (keep single quotes so Docker Compose preserves literal `$` signs):
```env
ADMIN_TOKEN='$argon2id$v=19$m=65540,t=3,p=4$<salt>$<hash>'
```
