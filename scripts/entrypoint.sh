#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# entrypoint.sh (backupC)
# Ruaj variablat e mjedisit ne /etc/backup.env (me leje 600) qe dcron t'i
# kete te disponueshme kur ekzekuton backup.sh, dhe nis crond ne foreground.
# ==============================================================================

ENV_FILE="/etc/backup.env"
umask 077

{
  for var in \
    TZ BACKUP_ENCRYPTION_KEY BACKUP_RETENTION_DAILY BACKUP_RETENTION_WEEKLY \
    BACKUP_RETENTION_MONTHLY PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD \
    BACKUP_PG_GLOBALS PG_GLOBALS_USER PG_GLOBALS_PASSWORD \
    MINIO_BACKUP_ENDPOINT BACKUP_S3_ACCESS_KEY BACKUP_S3_SECRET_KEY \
    MINIO_BUCKETS BACKUP_REPORT_ENABLED BACKUP_REPORT_URL INTERNAL_SERVICE_TOKEN
  do
    if [[ -n "${!var+x}" ]]; then
      printf 'export %s=%q\n' "$var" "${!var}"
    fi
  done
} > "$ENV_FILE"
chmod 600 "$ENV_FILE"

mkdir -p /backups/daily /backups/weekly /backups/monthly /backups/staging /backups/logs

SCHEDULE="${BACKUP_CRON_SCHEDULE:-0 2 * * *}"
CRON_FILE="/etc/crontabs/root"

cat > "$CRON_FILE" <<EOF
# Platforma Shkollore e Klubeve — backupC (GFS 7d/4w/12m)
${SCHEDULE} /usr/local/bin/backup.sh >> /backups/logs/backup.log 2>&1
EOF
chmod 600 "$CRON_FILE"

echo "[backupC] Crontab i konfiguruar: '${SCHEDULE}' (TZ=${TZ:-UTC})"
echo "[backupC] Retention GFS: daily=${BACKUP_RETENTION_DAILY:-7}, weekly=${BACKUP_RETENTION_WEEKLY:-4}, monthly=${BACKUP_RETENTION_MONTHLY:-12}"
exec crond -f -l 2
