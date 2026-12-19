# ThinkCentre Homelab (`nialls.world`)

Infrastructure-as-code and Docker Compose stacks powering a home server on a **Lenovo ThinkCentre Tiny** running **Debian 13 (Trixie)** with an attached **12 TB external media drive**.

This repository is documented for **two audiences**:
- **Curious (non-technical) friends & family** — start with [What Does This Box Actually Do?](#what-does-this-box-actually-do) right below.
- **Technical readers** — jump to the [Architecture Overview](#architecture-overview), [Service Directory](#service-directory), or the deep-dive guides in [`docs/`](docs/).

---

## What Does This Box Actually Do?

Sitting quietly in the living room is a tiny ex-office desktop computer plugged into the home router, a 12 TB hard drive, and a pair of speakers. Instead of paying for a dozen separate cloud subscriptions or relying on smart-home gadgets that phone home, this little computer runs a collection of private services for the house:

- **Private Cinema & TV Library (`Jellyfin` + `Seerr`)** — Works just like a personal Netflix. Anyone at home (or remotely) can browse and stream movies, TV shows, anime, and live TV on phones, laptops, or the living room TV. If something isn't in the library yet, you search for it on `requests.nialls.world`, click **Request**, and the server automatically finds, downloads, organises, and adds it to Jellyfin.
- **Wireless Living Room Speakers (`Music Assistant`)** — The speakers next to the server used to need a phone plugged in with an AUX cable. Now the server shows up directly inside the Spotify app as **Living Room Speakers**, so you can tap and stream wirelessly from anywhere in the house.
- **Whole-Home Ad Blocking & Clean Addresses (`Pi-hole` + `Caddy`)** — Acts as the home's phonebook (DNS) and traffic cop. It blocks ads and trackers across every device on the Wi-Fi automatically and lets every app live at a clean, padlock-secured address like `jellyfin.nialls.world` instead of cryptic IP numbers.
- **Custom Home Dashboard (`Homepage`)** — Opening `nialls.world` brings up a calm, forest-themed launchpad showing all services, whether they're online, what's currently playing, and how hard the server is working.
- **Private Password Manager (`Vaultwarden`)** — Self-hosted, Bitwarden-compatible vault at `vault.nialls.world` keeping logins and 2FA codes encrypted locally instead of in a third-party cloud.
- **24/7 Health Monitoring & Discord Alerts (`Prometheus` + `Grafana` + `Alertmanager`)** — Keeps an eye on temperature, memory, CPU, disk space, and live video transcoding. If the 12 TB drive disconnects, runs low on space, or the computer runs hot, it automatically sends a message to Discord.
- **Safe Remote Access (`Tailscale` + `Cloudflare Tunnel`)** — Lets devices reach the home network and services securely from anywhere in the world without exposing the whole home network to the public internet.

---

## Architecture Overview

Every service runs in an isolated Docker container organised into five Compose stacks under [`stacks/`](stacks/), on a host provisioned repeatably with Ansible ([`ansible/site.yml`](ansible/site.yml)).

```mermaid
flowchart TB
    subgraph Clients["Devices"]
        LAN["Home Wi-Fi & LAN<br/>(Phones, Laptops, Samsung TV)"]
        Remote["Remote Devices<br/>(Tailscale VPN / Internet)"]
    end

    subgraph Edge["Networking Stack (stacks/networking)"]
        Pihole["Pi-hole (host net)<br/>DNS + DHCP + Ad-Blocking<br/>*.nialls.world → 192.168.0.6"]
        CF["cloudflared<br/>Cloudflare Tunnel"]
        Caddy["Caddy Reverse Proxy<br/>Wildcard HTTPS via Cloudflare DNS-01"]
    end

    subgraph Media["Media & Audio Stack (stacks/media)"]
        Jellyfin["Jellyfin<br/>(Intel Quick Sync iGPU + 8 GB tmpfs)"]
        Seerr["Seerr (Requests)"]
        Arr["Sonarr · Radarr · Prowlarr · SABnzbd"]
        Dispatcharr["Dispatcharr (IPTV)"]
        MA["Music Assistant + ma-local-audio<br/>(Spotify Connect → ALSA)"]
    end

    subgraph Obs["Observability Stack (stacks/observability)"]
        Grafana["Grafana Dashboards"]
        Prom["Prometheus (30d TSDB)"]
        Exporters["Node Exporter & cAdvisor"]
        AM["Alertmanager → Discord"]
    end

    subgraph Dash["Homepage Stack (stacks/homepage)"]
        HP["Homepage Dashboard<br/>(Everforest Theme)"]
        DSP["docker-socket-proxy (RO)"]
    end

    subgraph Vault["Vaultwarden Stack (stacks/vaultwarden)"]
        VW["Vaultwarden<br/>(Bitwarden-Compatible Vault)"]
    end

    subgraph HW["ThinkCentre Host (Debian 13 · 192.168.0.6)"]
        Disk["/mnt/media12tb (12 TB ext4)"]
        Tmpfs["/mnt/jellyfin-transcodes (8 GB RAM)"]
        Speakers["3.5mm Speakers (ALSA plughw:0,0)"]
    end

    LAN -->|"DNS / DHCP"| Pihole
    LAN -->|"HTTPS (*.nialls.world)"| Caddy
    LAN -.->|"mDNS + Audio (5353/udp, 8097/tcp)"| MA
    Remote -->|"Tailscale / Tunnel"| CF
    Remote -->|"Tailscale subnet 192.168.0.0/24"| Caddy

    Caddy -->|"proxy network"| HP
    Caddy -->|"proxy network"| Jellyfin
    Caddy -->|"proxy network"| Seerr
    Caddy -->|"proxy network"| Arr
    Caddy -->|"proxy network"| Dispatcharr
    Caddy -->|"proxy network"| Grafana
    Caddy -->|"proxy network"| VW
    Caddy -->|"host:8080"| Pihole
    Caddy -->|"host:8095"| MA

    Seerr --> Arr --> Disk
    Jellyfin --> Disk
    Jellyfin --> Tmpfs
    MA --> Speakers
    HP --> DSP
    Prom --> Exporters
    Prom --> AM
    Grafana --> Prom
```

---

## Service Directory

All web services sit behind **Caddy** with automatic wildcard TLS (`nialls.world` and `*.nialls.world`). Unknown subdomains are dropped (`abort`).

| URL | Service | Stack | What it does |
| --- | --- | --- | --- |
| `https://nialls.world`<br>`https://home.nialls.world` | **Homepage** | `homepage` | Forest-themed dashboard with live service widgets & container stats |
| `https://jellyfin.nialls.world` | **Jellyfin** | `media` | Movie, TV & anime streaming with Intel Quick Sync hardware transcoding |
| `https://requests.nialls.world` | **Seerr** | `media` | Search and request new movies & TV shows |
| `https://music.nialls.world` | **Music Assistant** | `media` | Headless music server & Spotify Connect bridge to living room speakers |
| `https://sonarr.nialls.world` | **Sonarr** | `media` | Automated TV series tracking and library management |
| `https://radarr.nialls.world` | **Radarr** | `media` | Automated movie tracking and library management |
| `https://prowlarr.nialls.world` | **Prowlarr** | `media` | Centralised indexer manager feeding Sonarr & Radarr |
| `https://sab.nialls.world` | **SABnzbd** | `media` | Usenet download client |
| `https://dispatcharr.nialls.world` | **Dispatcharr** | `media` | IPTV stream management and proxy (with hardware acceleration) |
| `https://grafana.nialls.world` | **Grafana** | `observability` | System, container, and live media transcoding dashboards |
| `https://pihole.nialls.world/admin` | **Pi-hole** | `networking` | Network-wide ad blocking, local DNS, and DHCP server |
| `https://vault.nialls.world` | **Vaultwarden** | `vaultwarden` | Self-hosted Bitwarden-compatible password manager (with `/admin` UI) |

*Background infrastructure services (no public web route):* `cloudflared`, `ma-local-audio`, `prometheus`, `node-exporter`, `cadvisor`, `alertmanager`, and `dockerproxy`.

---

## Repository Structure

```text
.
├── Makefile                      # Convenience targets for Ansible and rsync deployments
├── ansible/
│   ├── ansible.cfg               # Ansible defaults (inventory, remote_user)
│   ├── inventory.ini             # ThinkCentre host definition (192.168.0.6)
│   ├── site.yml                  # Full Debian 13 host provisioning playbook
│   └── files/homelab-backup.sh   # Daily SQLite-safe backup script to 12 TB drive
├── stacks/
│   ├── networking/               # Caddy (custom xcaddy build), Pi-hole, cloudflared
│   ├── media/                    # Jellyfin, Seerr, *arr suite, Dispatcharr, Music Assistant
│   ├── observability/            # Prometheus, Grafana, Node Exporter, cAdvisor, Alertmanager
│   ├── homepage/                 # Homepage dashboard, Everforest CSS, docker-socket-proxy
│   └── vaultwarden/              # Vaultwarden password manager (SQLite + /admin UI)
└── docs/
    ├── architecture.md           # Host provisioning, storage, networking, firewall & security
    ├── stacks.md                 # Stack-by-stack config, volumes, alerts & required secrets
    └── engineering-notes.md      # Deep dives: 4K transcode tmpfs, Media Stats, Spotify audio
```

---

## Deployment Workflow

Configuration lives on a workstation and is pushed to the ThinkCentre (SSH alias `think`, IP `192.168.0.6`) using the [`Makefile`](Makefile):

```bash
# 1. Provision or update the Debian 13 host (packages, mounts, Docker, Tailscale, UFW)
make ansible-playbook

# 2. Sync a stack's configuration to /opt/stacks/<stack> on the server
make deploy-network
make deploy-media
make deploy-observability
make deploy-homepage
make deploy-vaultwarden
```

Then on the ThinkCentre host, apply changes for the updated stack:

```bash
cd /opt/stacks/<stack>
docker compose up -d
```

> **Note:** Secrets (`.env` files and `stacks/observability/alertmanager.yml`) are excluded via `.gitignore` and never committed. See [Secrets & Ignored Files](docs/stacks.md#secrets--gitignored-configuration) for the exact variables required when bootstrapping from scratch.

---

## Further Reading

- **[`docs/architecture.md`](docs/architecture.md)** — Host OS setup, TRaSH-guides storage layout, networking & DNS split, Tailscale, UFW firewall matrix, and security design.
- **[`docs/stacks.md`](docs/stacks.md)** — Complete breakdown of every Docker stack, hardware passthrough, Grafana/Prometheus alerts, and required environment variables.
- **[`docs/engineering-notes.md`](docs/engineering-notes.md)** — Write-ups on the trickier problems solved along the way:
  1. Fixing Jellyfin 4K transcoding overflows on an 8 GB RAM `tmpfs` (and making it monitorable).
  2. Building the Grafana **Media Stats** dashboard (including inode-based transcode detection).
  3. Headless ALSA audio & Spotify Connect via Music Assistant + Soloist (and why `librespot` was dropped).
