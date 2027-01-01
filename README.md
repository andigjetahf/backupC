# backupC — Backup Worker i Automatizuar GFS (CT 149 — 192.168.200.49)

Kontejner **outbound-only** (`dcron` + `pg_dump` + `mc` + `openssl`) pa portë inbound.

## Konfigurimi & Ngritja

```bash
cp .env.example .env
# Plotesoni PGPASSWORD (backup_reader), BACKUP_S3_* (read-only), BACKUP_ENCRYPTION_KEY
# Vendosni kopje te .env/celesave/certifikatave (opsional) ne ./data/configs-input/
chmod +x scripts/entrypoint.sh scripts/backup.sh scripts/restore-check.sh
docker compose up -d --build
```

## Politika & Verifikimi

- **Retention GFS (`ADR-017`)**: `7` ditore, `4` javore (të dielën), `12` mujore (data 01).
- **Enkriptim**: AES-256-CBC PBKDF2 (`-iter 200000`) + SHA-256 checksum.
- **MinIO**: `mc mirror --preserve --overwrite` (pa `--remove`) + `versions-manifest.jsonl` (`mc ls --recursive --versions --json`). Për replikim të plotë të versioneve historike S3 në prodhim, rekomandohet `mc replicate`.
- **Verifikim integriteti**: `docker compose exec backup /usr/local/bin/restore-check.sh` *(kontrollon SHA-256, deshifrimin, `pg_restore --list` dhe `tar -tzf`)*.
- **Imazhi `mc` (`2026-12-29`):** Meqë `minio/mc` u hoq nga Docker Hub, `Dockerfile`, `docker-compose.yml` dhe `.env.example` përdorin `pgsty/mc:latest` (përmes `MINIO_MC_IMAGE`). Gjatë build-it të parë në CT 149 verifikoni që binari gjendet te `/usr/bin/mc` brenda `pgsty/mc:latest`.
