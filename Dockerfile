ARG MINIO_MC_IMAGE=pgsty/mc:latest
FROM ${MINIO_MC_IMAGE} AS mc_bin

FROM alpine:3.20

RUN apk add --no-cache \
    bash \
    tzdata \
    curl \
    jq \
    tar \
    gzip \
    openssl \
    postgresql16-client \
    findutils \
    coreutils \
    dcron

COPY --from=mc_bin /usr/bin/mc /usr/local/bin/mc

COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/backup.sh /usr/local/bin/backup.sh
COPY scripts/restore-check.sh /usr/local/bin/restore-check.sh

RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/backup.sh /usr/local/bin/restore-check.sh \
    && mkdir -p /backups/daily /backups/weekly /backups/monthly /backups/staging /backups/logs /configs-input

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
