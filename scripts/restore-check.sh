#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# restore-check.sh (backupC)
# Verifikon integritetin (SHA-256 + deshifrim test + pg_restore --list) e
# backup-it me te fundit pa ndryshuar asnje databaze apo bucket aktiv.
# ==============================================================================

if [[ -f /etc/backup.env ]]; then
  # shellcheck disable=SC1091
  source /etc/backup.env
fi

TIER="${1:-daily}"
TARGET_BASE="/backups/${TIER}"

LATEST_DIR="$(find "$TARGET_BASE" -mindepth 1 -maxdepth 1 -type d | sort -r | head -n 1 || true)"
if [[ -z "$LATEST_DIR" ]]; then
  echo "[restore-check] Nuk u gjet asnje backup ne ${TARGET_BASE}."
  exit 1
fi

TMP_VERIFY="$(mktemp -d)"
trap 'rm -rf "$TMP_VERIFY"' EXIT

echo "[restore-check] Po verifikoj: ${LATEST_DIR}"

for SHA_FILE in "$LATEST_DIR"/*.sha256; do
  [[ -e "$SHA_FILE" ]] || continue
  # Ekzekuto verifikimin brenda dosjes perkatese (mbeshtet shtigjet relative ne daily/weekly/monthly)
  (cd "$LATEST_DIR" && sha256sum -c "$(basename "$SHA_FILE")")
done

PG_ENC="$(find "$LATEST_DIR" -maxdepth 1 -name 'postgres_*.dump.enc' | head -n 1 || true)"
if [[ -n "$PG_ENC" ]]; then
  PG_DEC="${TMP_VERIFY}/test.dump"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
    -pass env:BACKUP_ENCRYPTION_KEY \
    -in "$PG_ENC" -out "$PG_DEC"
  pg_restore --list "$PG_DEC" > /dev/null
  echo "[restore-check] OK: PostgreSQL dump deshifrohet dhe lexohet nga pg_restore."
fi

MINIO_ENC="$(find "$LATEST_DIR" -maxdepth 1 -name 'minio_buckets_*.tar.gz.enc' | head -n 1 || true)"
if [[ -n "$MINIO_ENC" ]]; then
  MINIO_DEC="${TMP_VERIFY}/minio.tar.gz"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
    -pass env:BACKUP_ENCRYPTION_KEY \
    -in "$MINIO_ENC" -out "$MINIO_DEC"
  tar -tzf "$MINIO_DEC" > /dev/null
  echo "[restore-check] OK: MinIO archive deshifrohet dhe kalohet nga tar -tzf."
fi

echo "[restore-check] Verifikimi perfundoi me sukses."
