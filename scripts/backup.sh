#!/usr/bin/env bash
# Logical backup of the rideshare database (lab 17).
# Custom format (-Fc): compressed, restorable table by table with pg_restore.
# Keeps the newest $KEEP dumps and deletes older ones. Schedule it daily with cron/launchd:
#   0 3 * * *  /path/to/auca-rideshare/scripts/backup.sh
set -euo pipefail
cd "$(dirname "$0")/.."
DB_NAME="${DB_NAME:-rideshare}"
KEEP="${KEEP:-7}"
mkdir -p backups
file="backups/${DB_NAME}_$(date +%Y%m%d_%H%M%S).dump"
pg_dump -Fc -d "$DB_NAME" -f "$file"
echo "backup: $file ($(du -h "$file" | cut -f1))"
# rotation: newest first, drop everything after the first $KEEP
ls -1t backups/${DB_NAME}_*.dump | tail -n +$((KEEP + 1)) | while read -r old; do rm -- "$old"; echo "removed old backup: $old"; done
