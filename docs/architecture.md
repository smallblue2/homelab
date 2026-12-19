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
1. **Base packages & automatic security patches**: `ca-certificates`, `curl`, `gnupg`, `git`, `htop`, `ufw`, `acl`, `rsync`, `alsa-utils`, `sqlite3`, and `unattended-upgrades` (security updates only, automatic reboot disabled).
2. **SSH hardening**: Drops `/etc/ssh/sshd_config.d/00-hardening.conf` disabling `PasswordAuthentication`, `KbdInteractiveAuthentication`, and `PermitRootLogin`, enforcing `PubkeyAuthentication yes` and `AllowUsers niall`, validated with `sshd -t` before restarting `ssh`.
3. **Resilient host DNS & IPv4 preference**:
   - Adds `nohook resolv.conf` to `/etc/dhcpcd.conf` so DHCP never overwrites host DNS.
   - Pins `/etc/resolv.conf` directly to public resolvers (`1.1.1.1`, `9.9.9.9`). This prevents a classic homelab chicken-and-egg problem: if the Pi-hole container stops or restarts, the ThinkCentre host itself can still resolve DNS to pull images or packages.
   - Sets `precedence ::ffff:0:0/96 100` in `/etc/gai.conf` to prefer IPv4 over IPv6.
4. **Storage mounts**: Persistent `/etc/fstab` entries via `ansible.posix.mount` for `/mnt/media12tb` and `/mnt/jellyfin-transcodes`.
5. **Docker CE**: Installs official Debian Trixie `docker-ce`, `containerd.io`, `docker-buildx-plugin`, and `docker-compose-plugin` via `deb822_repository`, adds `niall` to the `docker` group, configures `json-file` log rotation (`/etc/docker/daemon.json`, `10m` × `3`), and orders `docker.service` after `mnt-media12tb.mount`.
6. **Tailscale**: Installs from the Debian Trixie repository, enables `net.ipv4.ip_forward = 1` (`/etc/sysctl.d/99-tailscale.conf`), and—once authenticated—enforces:
   ```bash
   tailscale set --accept-dns=false --ssh --advertise-routes=192.168.0.0/24
   ```
7. **Directory & ownership layout**: Creates `/opt/appdata`, `/opt/stacks`, and the `/mnt/media12tb` hierarchy, ensures non-root container data directories exist as `1000:1000` (`0750`), and enforces `0600` on deployed stack secret files (`.env`, `alertmanager.yml`).
8. **Firewall (UFW)**: Declaratively configures UFW via `community.general.ufw` (deny incoming by default, scoped to LAN `eno1`/`192.168.0.0/24`, `tailscale0`, and Docker bridge `172.16.0.0/12`).
9. **Daily local backups**: Installs [`ansible/files/homelab-backup.sh`](../ansible/files/homelab-backup.sh) and `homelab-backup.timer` (daily at `04:00`) to archive `/opt/stacks` and `/opt/appdata` (using `sqlite3 .backup` for live DBs, excluding caches/TSDB) to `/mnt/media12tb/backups` with 14-day retention. Failures surface via `SystemdUnitFailed`.

---

## Storage & Filesystem Layout

### Host Paths

| Path | Backing Store | Mount Options / Ownership | Purpose |
| --- | --- | --- | --- |
| `/opt/stacks/<stack>` | Root SSD | `niall:niall` (`0775`) | Docker Compose files and configs synced via `rsync` |
| `/opt/appdata/<app>` | Root SSD | `1000:1000` (`0750`) | Persistent container state, SQLite DBs, Prometheus TSDB, Grafana DB |
| `/mnt/media12tb` | 12 TB USB `ext4` (`UUID=512d270b-...`) | `defaults,nofail,noatime,x-systemd.device-timeout=10s` (`passno=2`) | Media library and Usenet/torrent downloads. `nofail` + 10s timeout prevents boot hangs if unplugged; unmounted directory is set immutable (`chattr +i`) so containers cannot fill the root SSD if the drive disconnects. |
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
- Terminates TLS, aborts direct non-private/non-Tailscale client IPs (`@not_lan not remote_ip private_ranges 100.64.0.0/10`), and proxies requests by hostname (defined in [`stacks/networking/Caddyfile`](../stacks/networking/Caddyfile)), aborting any unrecognised subdomain (`handle { abort }`).
- Streams live IPTV through `dispatcharr.nialls.world` with `flush_interval -1` to disable response buffering.

### 3. Docker Networks & Host-Networked Exceptions

- **`proxy` (external bridge)**: Created by `stacks/networking` and joined as `external: true` by `media`, `grafana` (in `observability`), `homepage`, and `vaultwarden`. Containers talk over Docker's internal DNS by service name (e.g., `jellyfin:8096`, `grafana:3000`, `vaultwarden:8080`) with **no host ports published** except Caddy's `80`/`443`.
- **`monitoring` (external bridge)**: Created by `stacks/observability` to isolate `prometheus`, `cadvisor`, `alertmanager`, and `grafana` from media/download containers on `proxy`. Joined as `external: true` by `homepage` for its Prometheus/Alertmanager dashboard widgets.
- **`socket-proxy` (internal bridge)**: Private network inside `stacks/homepage` isolating `homepage` from the raw Docker socket via a read-only `docker-socket-proxy`.
- **`network_mode: host` containers** (only used where protocol or host visibility requires it):
  - `pihole` — Needs raw LAN access for DHCP broadcasts and port 53; web UI on `8080` is proxied by Caddy via `192.168.0.6:8080`.
  - `cloudflared` — Needs direct reachability to host services (e.g., SSH on `localhost:22`).
  - `node-exporter` — Scrapes host kernel, systemd, and filesystem metrics on port `9100` (reached by Prometheus via `host.docker.internal:9100`).
  - `music-assistant` & `ma-local-audio` — Require host networking for mDNS (`5353/udp`) and Spotify Connect LAN discovery; web UI on `8095` is proxied by Caddy via `192.168.0.6:8095`.

### 4. Remote Access (Tailscale + Cloudflare)

- **Tailscale**: Advertises the home subnet (`192.168.0.0/24`) and enables Tailscale SSH, letting trusted devices reach LAN services securely over WireGuard from anywhere (`--accept-dns=false` keeps host DNS independent).
- **Cloudflare Tunnel (`cloudflared`)**: Outbound-only tunnel managed in Cloudflare Zero Trust (capable of reaching host SSH on `localhost:22` without opening router ports).

---

## Firewall Matrix (UFW)

Managed declaratively via `community.general.ufw` in [`ansible/site.yml`](../ansible/site.yml) (default `deny` incoming, `allow` outgoing):

| Source / Interface | Action | Port / Protocol | Service / Purpose |
| --- | --- | --- | --- |
| Any | `ALLOW` | `41641/udp` | Tailscale WireGuard direct connections |
| `eno1` (IPv4 `0.0.0.0/0`) | `ALLOW` | `67/udp` | Pi-hole DHCP (`DISCOVER` originates from `0.0.0.0`) |
| LAN (`192.168.0.0/24`) | `LIMIT` | `22/tcp` | SSH (rate-limited, key-only, no root login) |
| LAN (`192.168.0.0/24`) | `ALLOW` | `53/tcp+udp` | Pi-hole DNS |
| LAN (`192.168.0.0/24`) | `ALLOW` | `80/tcp`, `443/tcp`, `443/udp` | Caddy HTTP, HTTPS, and HTTP/3 (QUIC) |
| LAN (`192.168.0.0/24`) | `ALLOW` | `5353/udp` | mDNS / Spotify Connect discovery |
| LAN (`192.168.0.0/24`) | `ALLOW` | `8095/tcp`, `8097/tcp` | Music Assistant Web UI and audio stream server |
| LAN (`192.168.0.0/24`) | `ALLOW` | `8927:8928/tcp` | Sendspin / Music Assistant local audio |
| LAN (`192.168.0.0/24`) | `ALLOW` | `32768:60999/tcp` | Spotify Connect Soloist dynamic ephemeral TCP ports |
| `tailscale0` | `LIMIT` | `22/tcp` | SSH over Tailscale |
| `tailscale0` | `ALLOW` | `53/tcp+udp` | Pi-hole DNS for Tailnet peers |
| `tailscale0` | `ALLOW` | `80/tcp`, `443/tcp`, `443/udp` | Caddy HTTP, HTTPS, and HTTP/3 (QUIC) |
| `tailscale0` | `ALLOW` | `8095/tcp`, `8097/tcp` | Music Assistant Web UI and audio stream server |
| Docker bridge (`172.16.0.0/12`) | `ALLOW` | `8080/tcp` | Caddy & Homepage → Pi-hole Web UI |
| Docker bridge (`172.16.0.0/12`) | `ALLOW` | `8095/tcp` | Caddy → Music Assistant Web UI |
| Docker bridge (`172.16.0.0/12`) | `ALLOW` | `9100/tcp` | Prometheus → Node Exporter |

---

## Security Highlights

- **No password SSH or root SSH**: Key-based auth only, enforced by Ansible.
- **Minimal published ports**: Application containers (`jellyfin`, `*arr`, `grafana`, `prometheus`, `homepage`, etc.) bind no host ports—only Caddy exposes HTTP/HTTPS.
- **Non-root containers**: `jellyfin`, `seerr`, `prometheus`, `alertmanager`, `grafana`, `homepage`, `vaultwarden`, and all LinuxServer `*arr` containers run as UID/GID `1000`.
- **Docker socket isolation**: `homepage` never mounts `/var/run/docker.sock`; it queries `docker-socket-proxy` (`CONTAINERS=1`, `POST=0`) over an `internal: true` Docker network.
- **LAN/Tailscale-only reverse proxy**: Caddy aborts requests from non-private, non-Tailscale IPs (`@not_lan`) on every handler.
- **Secrets hygiene**: `.gitignore` blocks all `*.env` files, `stacks/observability/.gitignore` excludes `alertmanager.yml`, and Ansible enforces `0600` permissions on deployed secret files.
