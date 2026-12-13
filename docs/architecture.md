# Architecture & Host Infrastructure

This document covers how the ThinkCentre Tiny host is provisioned, how storage is structured, how traffic flows across LAN and remote networks, and how security boundaries are enforced.

---

## Hardware & Host OS

| Component | Details |
| --- | --- |
| **Machine** | Lenovo ThinkCentre Tiny (x86_64) |
| **OS** | Debian 13 (Trixie) |
| **Static LAN IP** | `192.168.0.6` (router gateway `192.168.0.1`, subnet `192.168.0.0/24`) |
| **GPU / Transcoding** | Onboard Intel iGPU (`/dev/dri/renderD128`, Quick Sync Video) |
| **Audio Output** | Onboard Intel `sof-hda-dsp` 3.5mm jack (`ALSA plughw:0,0`) wired to living room speakers |
| **External Storage** | 12 TB USB drive (`ext4`) mounted at `/mnt/media12tb` |
| **Timezone** | `Europe/Dublin` |

---

## Host Provisioning (Ansible)

The server is bootstrapped idempotently via [`ansible/site.yml`](../ansible/site.yml) targeting `thinkcentre` (`192.168.0.6`) as user `niall` (configured in [`ansible/inventory.ini`](../ansible/inventory.ini) and [`ansible/ansible.cfg`](../ansible/ansible.cfg)).

What the playbook manages:
1. **Base packages**: `ca-certificates`, `curl`, `gnupg`, `git`, `htop`, `ufw`, `acl`, `rsync`, and `alsa-utils` (for direct ALSA audio without PulseAudio/PipeWire).
2. **SSH hardening**: Disables `PasswordAuthentication` and `PermitRootLogin`, validated with `sshd -t` before restarting `ssh`.
3. **Resilient host DNS & IPv4 preference**:
   - Adds `nohook resolv.conf` to `/etc/dhcpcd.conf` so DHCP never overwrites host DNS.
   - Pins `/etc/resolv.conf` directly to public resolvers (`1.1.1.1`, `9.9.9.9`). This prevents a classic homelab chicken-and-egg problem: if the Pi-hole container stops or restarts, the ThinkCentre host itself can still resolve DNS to pull images or packages.
   - Sets `precedence ::ffff:0:0/96 100` in `/etc/gai.conf` to prefer IPv4 over IPv6.
4. **Storage mounts**: Persistent `/etc/fstab` entries via `ansible.posix.mount` for `/mnt/media12tb` and `/mnt/jellyfin-transcodes`.
5. **Docker CE**: Installs official Debian Trixie `docker-ce`, `containerd.io`, `docker-buildx-plugin`, and `docker-compose-plugin` via `deb822_repository`, and adds `niall` to the `docker` group.
6. **Tailscale**: Installs from the Debian Trixie repository, enables `net.ipv4.ip_forward = 1` (`/etc/sysctl.d/99-tailscale.conf`), and—once authenticated—enforces:
   ```bash
   tailscale set --accept-dns=false --ssh --advertise-routes=192.168.0.0/24
   ```
7. **Directory & ownership layout**: Creates `/opt/appdata`, `/opt/stacks`, and the `/mnt/media12tb` hierarchy, ensuring non-root container data directories are owned by `1000:1000` (`0775`).
8. **Firewall (UFW)**: Configures and enables UFW rules for LAN, Docker bridge, and public/service ports.

---

## Storage & Filesystem Layout

### Host Paths

| Path | Backing Store | Mount Options / Ownership | Purpose |
| --- | --- | --- | --- |
| `/opt/stacks/<stack>` | Root SSD | `niall:niall` (`0775`) | Docker Compose files and configs synced via `rsync` |
| `/opt/appdata/<app>` | Root SSD | `1000:1000` (`0775`) | Persistent container state, SQLite DBs, Prometheus TSDB, Grafana DB |
| `/mnt/media12tb` | 12 TB USB `ext4` (`UUID=512d270b-...`) | `defaults,nofail` (`passno=2`) | Media library and Usenet/torrent downloads. `nofail` prevents boot hangs if unplugged. |
| `/mnt/jellyfin-transcodes` | 8 GB RAM (`tmpfs`) | `defaults,noatime,size=8G,uid=1000,gid=1000,mode=0755` | High-speed RAM scratch disk for Jellyfin transcoding (zero SSD wear, visible to host `node_exporter`) |

### TRaSH-Guides Media Layout (`/mnt/media12tb`)

Media directories follow the [TRaSH Guides](https://trash-guides.info/Hardlinks/How-to-setup-for/Docker/) structure so Sonarr and Radarr can perform **instant atomic moves and hardlinks** instead of slow cross-filesystem copies:

```text
/mnt/media12tb/
├── media/
│   ├── movies/      # Mounted into Jellyfin (/data/media) and Radarr (/data)
│   ├── tv/          # Mounted into Jellyfin (/data/media) and Sonarr (/data)
│   └── anime/
├── usenet/          # Mounted into SABnzbd (/data/usenet) and *arr (/data)
└── torrents/
```

Because `sonarr` and `radarr` mount the parent `/mnt/media12tb:/data`, completed downloads in `/data/usenet` and final library paths in `/data/media/...` exist on the exact same filesystem inside the container.

---

## Networking, DNS & TLS

### 1. Local DNS & DHCP (Pi-hole)

Pi-hole runs with `network_mode: host` and `NET_ADMIN` to serve both DNS (`53/tcp+udp`) and DHCP (`67/udp`) for the entire home LAN:
- **DHCP range**: `192.168.0.10` – `192.168.0.254` (gateway `192.168.0.1`).
- **Static reservations**: Samsung TV (`b0:f2:f6:c8:7b:d6`) pinned to `192.168.0.50` (`tizentube`).
- **Upstream DNS**: Cloudflare (`1.1.1.1`) and Quad9 (`9.9.9.9`).
- **Split-horizon wildcard DNS**: `FTLCONF_misc_dnsmasq_lines: "address=/nialls.world/192.168.0.6"` resolves `nialls.world` and every `*.nialls.world` subdomain directly to the ThinkCentre's LAN IP (`192.168.0.6`), keeping all home traffic local without hair-pinning through the internet.

### 2. Reverse Proxy & Wildcard HTTPS (Caddy)

Caddy is built via a custom [`stacks/networking/Dockerfile`](../stacks/networking/Dockerfile) using `xcaddy` with the `github.com/caddy-dns/cloudflare` plugin:
- Uses **Cloudflare DNS-01 ACME challenges** to obtain valid Let's Encrypt wildcard certificates for `nialls.world` and `*.nialls.world` without needing to expose services publicly on port 80.
- Listens on `80/tcp`, `443/tcp`, and `443/udp` (HTTP/3 QUIC).
- Terminates TLS and proxies requests by hostname (defined in [`stacks/networking/Caddyfile`](../stacks/networking/Caddyfile)), aborting any unrecognised subdomain (`handle { abort }`).
- Streams live IPTV through `dispatcharr.nialls.world` with `flush_interval -1` to disable response buffering.

### 3. Docker Networks & Host-Networked Exceptions

- **`proxy` (external bridge)**: Created by `stacks/networking` and joined as `external: true` by `media`, `observability`, and `homepage`. Containers talk over Docker's internal DNS by service name (e.g., `jellyfin:8096`, `grafana:3000`, `prometheus:9090`) with **no host ports published** except Caddy's `80`/`443`.
- **`socket-proxy` (internal bridge)**: Private network inside `stacks/homepage` isolating `homepage` from the raw Docker socket via a read-only `docker-socket-proxy`.
- **`network_mode: host` containers** (only used where protocol or host visibility requires it):
  - `pihole` — Needs raw LAN access for DHCP broadcasts and port 53; web UI on `8080` is proxied by Caddy via `192.168.0.6:8080`.
  - `cloudflared` — Needs direct reachability to host services (e.g., SSH on `localhost:22`).
  - `cloudflare-ddns` — Lightweight host-networked IPv4 updater.
  - `node-exporter` — Scrapes host kernel, systemd, and filesystem metrics on port `9100` (reached by Prometheus via `host.docker.internal:9100`).
  - `music-assistant` & `ma-local-audio` — Require host networking for mDNS (`5353/udp`) and Spotify Connect LAN discovery; web UI on `8095` is proxied by Caddy via `192.168.0.6:8095`.

### 4. Remote Access (Tailscale + Cloudflare)

- **Tailscale**: Advertises the home subnet (`192.168.0.0/24`) and enables Tailscale SSH, letting trusted devices reach LAN services securely over WireGuard from anywhere (`--accept-dns=false` keeps host DNS independent).
- **Cloudflare Tunnel (`cloudflared`)**: Outbound-only tunnel managed in Cloudflare Zero Trust (capable of reaching host SSH on `localhost:22` without opening router ports).
- **Dynamic DNS (`cloudflare-ddns`)**: Keeps the public IPv4 A record for `nialls.world` updated (`PROXIED=false`, `IP6_PROVIDER=none`).

---

## Firewall Matrix (UFW)

Managed declaratively in [`ansible/site.yml`](../ansible/site.yml):

| Source | Port / Protocol | Service / Purpose |
| --- | --- | --- |
| Any | `22/tcp` | SSH (key-only, no root login) |
| Any | `53/tcp+udp` | Pi-hole DNS |
| Any | `67/udp` | Pi-hole DHCP |
| Any | `80/tcp`, `443/tcp`, `443/udp` | Caddy HTTP, HTTPS, and HTTP/3 (QUIC) |
| Any | `41641/udp` | Tailscale WireGuard direct connections |
| LAN (`192.168.0.0/24`) | `8095/tcp` | Music Assistant Web UI |
| LAN (`192.168.0.0/24`) | `8097/tcp` | Music Assistant audio stream server |
| LAN (`192.168.0.0/24`) | `5353/udp` | mDNS / Spotify Connect discovery |
| Docker bridge (`172.16.0.0/12`) | `8080/tcp` | Caddy → Pi-hole Web UI |
| Docker bridge (`172.16.0.0/12`) | `8095/tcp` | Caddy → Music Assistant Web UI |
| Docker bridge (`172.16.0.0/12`) | `9100/tcp` | Prometheus → Node Exporter |

> **Note on Spotify Soloist:** The Spotify Connect Soloist plugin also uses dynamic TCP ports on the LAN (`192.168.0.0/24`) for Spotify app handshakes—see [Engineering Notes](engineering-notes.md#3-headless-living-room-audio--spotify-connect) for details.

---

## Security Highlights

- **No password SSH or root SSH**: Key-based auth only, enforced by Ansible.
- **Minimal published ports**: Application containers (`jellyfin`, `*arr`, `grafana`, `prometheus`, `homepage`, etc.) bind no host ports—only Caddy exposes HTTP/HTTPS.
- **Non-root containers**: `jellyfin`, `seerr`, `prometheus`, `alertmanager`, `grafana`, `homepage`, and all LinuxServer `*arr` containers run as UID/GID `1000`.
- **Docker socket isolation**: `homepage` never mounts `/var/run/docker.sock`; it queries `docker-socket-proxy` (`CONTAINERS=1`, `POST=0`) over an `internal: true` Docker network.
- **Hardened DDNS container**: `cloudflare-ddns` runs with `read_only: true`, `cap_drop: [all]`, and `no-new-privileges:true`.
- **Secrets hygiene**: `.gitignore` blocks all `*.env` files, and `stacks/observability/.gitignore` excludes `alertmanager.yml` (which holds Discord webhook URLs).
