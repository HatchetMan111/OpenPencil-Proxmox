#!/bin/sh
# Sichert PostgreSQL und den S3-Objektspeicher (SeaweedFS-Volume) nach
# /root/openpencil-backups/<Zeitstempel>/ – Ausgabe: der Backup-Ordner.
# Datenbank und Storage gehören zusammen (siehe README „Backup & Restore").
set -eu
cd /opt/openpencil
stamp=$(date +%Y%m%d-%H%M%S)
dir="/root/openpencil-backups/$stamp"
umask 077
mkdir -p "$dir"
docker compose exec -T postgres pg_dump -U openpencil -Fc openpencil > "$dir/database.dump"
docker run --rm -v openpencil-storage:/data:ro -v "$dir":/backup postgres:17-alpine \
  tar czf /backup/storage.tar.gz -C /data .
printf '%s\n' "$dir"
