#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# backup.sh (backupC — CT 149)
# Ekzekuton backup te enkriptuar (AES-256-CBC PBKDF2) + SHA-256 checksum per:
#   1) PostgreSQL 16 (dbC — te 4 skemat auth, route, club, core)
#   2) MinIO (storageC — mc mirror + versions-manifest.jsonl)
#   3) Arkivin e konfigurimeve/sekreteve (/configs-input, nese ka skedare)
# Zbaton rotacionin GFS: 7 ditore, 4 javore (te dielen), 12 mujore (data 01).
#
# Deshifrimi manual:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
#     -pass env:BACKUP_ENCRYPTION_KEY -in <skedari.enc> -out <dalja>
#
# Shenim mbi MinIO Versioning:
#   mc mirror sinkronizon gjendjen aktuale te objekteve. Ky skript ruan edhe
#   versions-manifest.jsonl (mc ls --recursive --versions --json). Per replikim
#   te vazhdueshem te te gjitha versioneve historike S3 ne nje target dytesor,
#   konfiguroni MinIO Bucket/Site Replication (mc replicate).
# ==============================================================================

if [[ -f /etc/backup.env ]]; then
  # shellcheck disable=SC1091
  source /etc/backup.env
fi

LOCK_DIR="/tmp/backupc.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "[backupC] $(date -u +%FT%TZ) ERROR: Nje tjeter proces backup eshte aktiv."
  exit 1
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

if [[ -z "${BACKUP_ENCRYPTION_KEY:-}" || ${#BACKUP_ENCRYPTION_KEY} -lt 16 ]]; then
  echo "[backupC] ERROR: BACKUP_ENCRYPTION_KEY mungon ose eshte shume e shkurter (<16 karaktere)."
  exit 1
fi

STARTED_AT="$(date -u +%FT%TZ)"
RUN_ID="$(date -u +%Y%m%d_%H%M%SZ)"
DAY_OF_WEEK="$(date +%u)"   # 7 = E die
DAY_OF_MONTH="$(date +%d)"  # 01 = Dita e pare e muajit

DAILY_DIR="/backups/daily/${RUN_ID}"
WEEKLY_BASE="/backups/weekly"
MONTHLY_BASE="/backups/monthly"
STAGING_MINIO="/backups/staging/minio"
TMP_WORK="/tmp/backup_work_${RUN_ID}"

mkdir -p "$DAILY_DIR" "$WEEKLY_BASE" "$MONTHLY_BASE" "$STAGING_MINIO" "$TMP_WORK"
CURRENT_TARGET="init"
on_error() {
  local rc=$?
  echo "[backupC] $(date -u +%FT%TZ) ERROR (exit=${rc}) gjate fazes: ${CURRENT_TARGET}"
  report_status "$CURRENT_TARGET" "failed" 0 "" "" || true
}
trap 'on_error' ERR
trap 'rm -rf "$TMP_WORK"; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

encrypt_and_hash() {
  local src="$1"
  local dst="${2}.enc"
  local dst_dir
  local dst_name
  dst_dir="$(dirname "$dst")"
  dst_name="$(basename "$dst")"
  openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000 \
    -pass env:BACKUP_ENCRYPTION_KEY \
    -in "$src" -out "$dst"
  # Ruaj emrin relativ te skedarit ne .sha256 qe promovimi ne weekly/monthly
  # te mbetet i vlefshem edhe pasi kopja ne daily/ te fshihet nga rotacioni
  (cd "$dst_dir" && sha256sum "$dst_name" > "${dst_name}.sha256")
}

report_status() {
  local target="$1"
  local status="$2"
  local size_bytes="$3"
  local artifact_ref="$4"
  local checksum="$5"
  local finished_at
  finished_at="$(date -u +%FT%TZ)"

  if [[ "${BACKUP_REPORT_ENABLED:-false}" != "true" ]]; then
    return 0
  fi

  local payload
  payload="$(jq -n \
    --arg target "$target" \
    --arg status "$status" \
    --argjson size_bytes "$size_bytes" \
    --arg artifact_ref "$artifact_ref" \
    --arg checksum "$checksum" \
    --arg started_at "$STARTED_AT" \
    --arg finished_at "$finished_at" \
    '{target:$target,status:$status,size_bytes:$size_bytes,artifact_ref:$artifact_ref,checksum:$checksum,started_at:$started_at,finished_at:$finished_at}')"

  curl -fsS -X POST "${BACKUP_REPORT_URL}" \
    -H "Content-Type: application/json" \
    -H "X-Internal-Service-Token: ${INTERNAL_SERVICE_TOKEN:-}" \
    -d "$payload" >/dev/null || echo "[backupC] WARN: Callback raportimi deshtoi per target=${target}"
}

rotate_dir() {
  local base="$1"
  local keep="$2"
  local count
  mapfile -t dirs < <(find "$base" -mindepth 1 -maxdepth 1 -type d | sort -r)
  count="${#dirs[@]}"
  if (( count > keep )); then
    for (( i=keep; i<count; i++ )); do
      echo "[backupC] Rotate: duke fshire ${dirs[$i]}"
      rm -rf "${dirs[$i]}"
    done
  fi
}

echo "[backupC] ===== Nisja e backup-it ${RUN_ID} ====="

# ------------------------------------------------------------------------------
# 1. PostgreSQL 16 Backup (dbC)
# ------------------------------------------------------------------------------
CURRENT_TARGET="postgres"
PG_DUMP_RAW="${TMP_WORK}/postgres_${PGDATABASE}_${RUN_ID}.dump"
PG_DUMP_DST="${DAILY_DIR}/postgres_${PGDATABASE}_${RUN_ID}.dump"

echo "[backupC] [1/3] pg_dump ${PGHOST}:${PGPORT}/${PGDATABASE}..."
pg_dump --format=custom --compress=9 --no-owner --no-acl \
  --file="$PG_DUMP_RAW"
encrypt_and_hash "$PG_DUMP_RAW" "$PG_DUMP_DST"
rm -f "$PG_DUMP_RAW"

PG_SIZE="$(stat -c%s "${PG_DUMP_DST}.enc")"
PG_HASH="$(awk '{print $1}' "${PG_DUMP_DST}.enc.sha256")"
report_status "postgres" "ok" "$PG_SIZE" "${PG_DUMP_DST}.enc" "$PG_HASH"

# Backup opsional i roleve globale (vetem nese eshte aktivizuar shprehimisht)
if [[ "${BACKUP_PG_GLOBALS:-false}" == "true" && -n "${PG_GLOBALS_USER:-}" ]]; then
  echo "[backupC] [1b/3] pg_dumpall --roles-only..."
  PG_GLOBALS_RAW="${TMP_WORK}/postgres_roles_${RUN_ID}.sql"
  PG_GLOBALS_DST="${DAILY_DIR}/postgres_roles_${RUN_ID}.sql"
  PGUSER="$PG_GLOBALS_USER" PGPASSWORD="${PG_GLOBALS_PASSWORD:-}" \
    pg_dumpall --roles-only --file="$PG_GLOBALS_RAW"
  encrypt_and_hash "$PG_GLOBALS_RAW" "$PG_GLOBALS_DST"
  rm -f "$PG_GLOBALS_RAW"
fi

# ------------------------------------------------------------------------------
# 2. MinIO Object Storage Backup (storageC)
# ------------------------------------------------------------------------------
CURRENT_TARGET="minio"
echo "[backupC] [2/3] mc mirror nga ${MINIO_BACKUP_ENDPOINT}..."
mc alias set storage "${MINIO_BACKUP_ENDPOINT}" "${BACKUP_S3_ACCESS_KEY}" "${BACKUP_S3_SECRET_KEY}" >/dev/null

MANIFEST_DIR="${TMP_WORK}/manifests"
mkdir -p "$MANIFEST_DIR"

for BUCKET in ${MINIO_BUCKETS:-club-materials student-projects}; do
  mkdir -p "${STAGING_MINIO}/${BUCKET}"
  # Pa --remove per te shmangur fshirjen aksidentale ne staging (mbrojtje anti-ransomware)
  mc mirror --preserve --overwrite "storage/${BUCKET}" "${STAGING_MINIO}/${BUCKET}"
  # Manifest i plote i te gjitha versioneve historike (versionId, size, isLatest)
  mc ls --recursive --versions --json "storage/${BUCKET}" > "${MANIFEST_DIR}/${BUCKET}.versions-manifest.jsonl"
done

MINIO_TAR_RAW="${TMP_WORK}/minio_buckets_${RUN_ID}.tar.gz"
MINIO_TAR_DST="${DAILY_DIR}/minio_buckets_${RUN_ID}.tar.gz"
tar -czf "$MINIO_TAR_RAW" -C /backups/staging minio -C "$TMP_WORK" manifests
encrypt_and_hash "$MINIO_TAR_RAW" "$MINIO_TAR_DST"
rm -f "$MINIO_TAR_RAW"

MINIO_SIZE="$(stat -c%s "${MINIO_TAR_DST}.enc")"
MINIO_HASH="$(awk '{print $1}' "${MINIO_TAR_DST}.enc.sha256")"
report_status "minio" "ok" "$MINIO_SIZE" "${MINIO_TAR_DST}.enc" "$MINIO_HASH"

# ------------------------------------------------------------------------------
# 3. Arkivi i Konfigurimeve / Sekreteve (/configs-input)
# ------------------------------------------------------------------------------
CURRENT_TARGET="configs"
if [[ -d /configs-input ]] && [[ -n "$(ls -A /configs-input 2>/dev/null || true)" ]]; then
  echo "[backupC] [3/3] Arkivimi i /configs-input..."
  CFG_TAR_RAW="${TMP_WORK}/configs_${RUN_ID}.tar.gz"
  CFG_TAR_DST="${DAILY_DIR}/configs_${RUN_ID}.tar.gz"
  tar -czf "$CFG_TAR_RAW" -C /configs-input .
  encrypt_and_hash "$CFG_TAR_RAW" "$CFG_TAR_DST"
  rm -f "$CFG_TAR_RAW"

  CFG_SIZE="$(stat -c%s "${CFG_TAR_DST}.enc")"
  CFG_HASH="$(awk '{print $1}' "${CFG_TAR_DST}.enc.sha256")"
  report_status "configs" "ok" "$CFG_SIZE" "${CFG_TAR_DST}.enc" "$CFG_HASH"
else
  echo "[backupC] [3/3] /configs-input bosh — po anashkalohet arkivi i konfigurimeve."
fi

# ------------------------------------------------------------------------------
# 4. Promovimi & Rotacioni GFS (7 ditore / 4 javore / 12 mujore)
# ------------------------------------------------------------------------------
CURRENT_TARGET="rotation"
if [[ "$DAY_OF_WEEK" == "7" ]]; then
  echo "[backupC] Promovim ne backup javor: ${WEEKLY_BASE}/${RUN_ID}"
  cp -a "$DAILY_DIR" "${WEEKLY_BASE}/${RUN_ID}"
fi

if [[ "$DAY_OF_MONTH" == "01" ]]; then
  echo "[backupC] Promovim ne backup mujor: ${MONTHLY_BASE}/${RUN_ID}"
  cp -a "$DAILY_DIR" "${MONTHLY_BASE}/${RUN_ID}"
fi

rotate_dir "/backups/daily"   "${BACKUP_RETENTION_DAILY:-7}"
rotate_dir "$WEEKLY_BASE"     "${BACKUP_RETENTION_WEEKLY:-4}"
rotate_dir "$MONTHLY_BASE"    "${BACKUP_RETENTION_MONTHLY:-12}"

echo "[backupC] ===== Backup ${RUN_ID} perfundoi me sukses ====="
