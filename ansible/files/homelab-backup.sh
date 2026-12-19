#!/usr/bin/env bash
set -euo pipefail

BACKUP_ROOT="/mnt/media12tb/backups"
RETENTION_DAYS=14
DATE="$(date +%F)"
ARCHIVE="${BACKUP_ROOT}/homelab-${DATE}.tar.gz"
TMP_ARCHIVE="${ARCHIVE}.tmp"

# Refuse to run if the 12TB media drive is not mounted (surfaces via SystemdUnitFailed)
if ! mountpoint -q /mnt/media12tb; then
  echo "ERROR: /mnt/media12tb is not mounted; aborting backup." >&2
  exit 1
fi

install -d -m 0750 "${BACKUP_ROOT}"

# Stage on disk (/var/tmp) rather than /tmp (which is tmpfs on Debian 13)
STAGE="$(mktemp -d /var/tmp/homelab-backup.XXXXXX)"
trap 'rm -rf "${STAGE}" "${TMP_ARCHIVE}"' EXIT

if [ -d /opt/stacks ]; then
  mkdir -p "${STAGE}/opt/stacks"
  rsync -a /opt/stacks/ "${STAGE}/opt/stacks/"
fi

if [ -d /opt/appdata ]; then
  mkdir -p "${STAGE}/opt/appdata"
  rsync -a \
    --exclude 'jellyfin/cache/' \
    --exclude 'music-assistant/.cache/' \
    --exclude 'prometheus/' \
    --exclude 'plex/' \
    --exclude '*.db' \
    --exclude '*.db-wal' \
    --exclude '*.db-shm' \
    --exclude '*.sqlite' \
    --exclude '*.sqlite-wal' \
    --exclude '*.sqlite-shm' \
    --exclude '*.sqlite3' \
    --exclude '*.sqlite3-wal' \
    --exclude '*.sqlite3-shm' \
    --exclude '*.log' \
    --exclude '*.log.*' \
    /opt/appdata/ "${STAGE}/opt/appdata/"

  # Hot-backup SQLite databases transactionally without stopping containers
  while IFS= read -r -d '' db; do
    dest="${STAGE}${db}"
    mkdir -p "$(dirname "${dest}")"
    if ! sqlite3 "${db}" ".timeout 5000" ".backup '${dest}'" 2>/dev/null; then
      rm -f "${dest}"
      cp -a "${db}" "${dest}"
    fi
  done < <(find /opt/appdata \
    \( -path '/opt/appdata/jellyfin/cache' \
       -o -path '/opt/appdata/music-assistant/.cache' \
       -o -path '/opt/appdata/prometheus' \
       -o -path '/opt/appdata/plex' \) -prune \
    -o -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)
fi

tar -czf "${TMP_ARCHIVE}" -C "${STAGE}" opt
chmod 0600 "${TMP_ARCHIVE}"
mv "${TMP_ARCHIVE}" "${ARCHIVE}"

find "${BACKUP_ROOT}" -maxdepth 1 -type f -name 'homelab-*.tar.gz' -mtime "+${RETENTION_DAYS}" -delete
