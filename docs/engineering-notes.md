# Engineering Notes & Decisions

A record of the real-world problems hit while building this homelab, why specific architectural choices were made, and operational notes for maintaining the system.

---

## 1. Jellyfin 4K Transcoding & the 8 GB `tmpfs` Overflow Fix

### The Problem
Jellyfin writes temporary HLS video segments to `/transcodes` whenever a client needs on-the-fly transcoding or remuxing. Storing `/transcodes` in RAM (`tmpfs`) eliminates heavy SSD write wear and speeds up seeking—but during **4K remux/transcoding**, the 8 GB `tmpfs` filled to 100% and broke playback.

**Root cause:** At ~58 MB per 6-second 4K segment, Jellyfin's default buffer settings kept far more than 8 GB of segments alive simultaneously:
- Default segment retention (**Time to keep segments**): `720s` (120 segments ≈ ~7 GB)
- Default throttle buffer (**Throttle after**): `180s` (30 segments ahead ≈ ~1.7 GB)
- Combined peak: **> 8.7 GB** on a single 4K stream.

Additionally, when `tmpfs` was declared directly inside Jellyfin's Docker Compose `tmpfs:` block, it lived inside Docker's container mount namespace—meaning host-level `node_exporter` couldn't see or graph its utilisation.

### The Fix
1. **Tuned Jellyfin transcoding retention:** Lowered **Time to keep segments** and **Throttle after** in Jellyfin's Dashboard → Playback → Transcoding settings so active segment buffers remain well under 8 GB.
2. **Moved `tmpfs` to the host via Ansible:** Defined `/mnt/jellyfin-transcodes` directly in [`ansible/site.yml`](../ansible/site.yml) using `ansible.posix.mount`:
   ```yaml
   path: /mnt/jellyfin-transcodes
   src: tmpfs
   fstype: tmpfs
   opts: defaults,noatime,size=8G,uid=1000,gid=1000,mode=0755
   state: mounted
   ```
3. **Bind-mounted into Jellyfin:** Mounted `/mnt/jellyfin-transcodes:/transcodes` in [`stacks/media/docker-compose.yaml`](../stacks/media/docker-compose.yaml). Because `node-exporter` mounts `/:/rootfs:ro,rslave`, the host `tmpfs` now appears natively in Prometheus filesystem metrics (`mountpoint="/mnt/jellyfin-transcodes"`).

---

## 2. Grafana "Media Stats" Dashboard

Once `/mnt/jellyfin-transcodes` was visible to `node_exporter`, a dedicated **Media Stats** Grafana dashboard was built (24-column GridLayout, `10s` auto-refresh) backed by Prometheus:

| Panel | Type | What It Tracks |
| --- | --- | --- |
| **Media FS Used** | Gauge (`%`) | Used percentage of the 12 TB external drive (`/mnt/media12tb`). |
| **Transcoding Status** | Stat (`Idle` / `Active`) | Detects whether Jellyfin is actively writing segments into `/mnt/jellyfin-transcodes` using **inode count** (`used inodes > 1`, since an empty mounted filesystem uses 1 root inode). This catches transcode activity immediately, even before megabytes accumulate. |
| **`/transcodes` Utilisation** | Gauge (`%`) | Live percentage utilisation of the 8 GB RAM `tmpfs`. |
| **`/transcodes` Used Space** | Time-series (full-width, bytes) | Byte usage over time with an `8 GiB` `softMax` and colour thresholds at `6 GiB` (orange) and `7 GiB` (red). |

> **Tip:** The Grafana datasource is provisioned via [`stacks/observability/grafana/provisioning/datasources/prometheus.yml`](../stacks/observability/grafana/provisioning/datasources/prometheus.yml), while dashboards created in the UI persist inside `/opt/appdata/grafana`.

---

## 3. Headless Living Room Audio & Spotify Connect

### The Goal
Stream Spotify wirelessly from phones or laptops straight to the wired speakers sitting next to the ThinkCentre—without plugging an AUX cable into a phone or running a heavy desktop audio stack.

### Host Audio Setup (Direct ALSA)
- Installed `alsa-utils` via [`ansible/site.yml`](../ansible/site.yml), intentionally **skipping PulseAudio and PipeWire** to keep the headless Debian server minimal and deterministic.
- Identified the ThinkCentre's onboard Intel `sof-hda-dsp` 3.5mm audio output as **`plughw:0,0`** (card `0`, device `0`).

### Why `librespot` Was Replaced
An initial standalone `librespot` container failed with Spotify's `error audio key 0 1` (legacy eSDK v1 audio key refusal). Rather than chasing unofficial reverse-engineered protocol workarounds, the audio setup was rebuilt around **Music Assistant** and Spotify's official **Soloist** engine.

### Final Architecture (`stacks/media/docker-compose.yaml`)
1. **`music-assistant`** (`ghcr.io/music-assistant/server:latest`):
   - Runs with `network_mode: host` (required for mDNS and Spotify Connect LAN discovery).
   - Persists config to `/opt/appdata/music-assistant:/data`.
   - Web UI proxied by Caddy at `https://music.nialls.world` → `192.168.0.6:8095`.
2. **`ma-local-audio`** (`ghcr.io/music-assistant/local-audio-addon:latest`):
   - Runs with `network_mode: host` and passes `/dev/snd:/dev/snd` directly to the container.
   - Exposes the speakers via Sendspin as `SENDSPIN_NAME=Living Room Speakers`, targeting `SENDSPIN_OUTPUT=plughw:0,0` with `SENDSPIN_ALLOW_UNPAIRED=true`.
3. **Spotify Connect (Soloist) Setup**:
   - Configured the Spotify Connect Plugin inside Music Assistant using the official **Spotify Soloist** engine with a personal API key from Spotify for Developers, bound to **Living Room Speakers**.
   - Appears natively in the Spotify mobile/desktop app's Connect picker with full playback and queue control.
4. **Firewall Rules (UFW)**:
   - Docker bridge (`172.16.0.0/12`) → `8095/tcp` so Caddy can proxy `music.nialls.world`.
   - LAN (`192.168.0.0/24`) → `5353/udp` (mDNS discovery), `8095/tcp` (UI), `8097/tcp` (Music Assistant audio stream server).
   - **Note:** Spotify Soloist also binds dynamic TCP ports on the LAN (`192.168.0.0/24`) during Connect sessions; if you ever re-bootstrap UFW from scratch and Spotify Connect discovery works but playback fails to connect, verify LAN access for Soloist's TCP ports.

---

## 4. Operational Cheat Sheet

### Deploying Config Changes
From your local workstation (with SSH alias `think` pointing to `192.168.0.6`):

```bash
# Re-apply host configuration (packages, mounts, UFW, Tailscale)
make ansible-playbook

# Sync stack configs to /opt/stacks/<stack>
make deploy-network
make deploy-media
make deploy-observability
make deploy-homepage
```

Then SSH into the server (`ssh think`) and recreate any modified containers:

```bash
cd /opt/stacks/<stack>
docker compose up -d
```

For Caddy (custom `Dockerfile` with `xcaddy` Cloudflare DNS plugin), rebuild when upgrading Caddy:

```bash
cd /opt/stacks/networking
docker compose up -d --build caddy
```

### Reloading Configs Without Full Restarts
- **Caddy**: `docker exec caddy caddy reload --config /etc/caddy/Caddyfile`
- **Prometheus**: Enabled via `--web.enable-lifecycle`, so rules/scrape edits can be hot-reloaded:
  `docker exec prometheus wget -qO- --post-data='' http://localhost:9090/-/reload`

### Verifying Hardware Passthrough
- **Intel Quick Sync render group GID** (referenced as `group_add: "992"` in Jellyfin):
  ```bash
  getent group render
  ```
- **ALSA playback devices & mixer volume** (for `ma-local-audio` `plughw:0,0`):
  ```bash
  aplay -l
  alsamixer
  ```
