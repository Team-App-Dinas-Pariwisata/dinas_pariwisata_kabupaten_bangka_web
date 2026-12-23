#!/usr/bin/env bash
# Consistent logical backup of the app database, compressed with zstd.
#   backup-db.sh [label]   label defaults to "daily"
# Keeps 14 days locally. If RCLONE_REMOTE is set in .env (e.g. r2:siparik-backups),
# each file is also copied off the VM with rclone.
set -Eeuo pipefail
trap 'echo "[backup] FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
umask 077
ROOT=/srv/siparik
DEST="$ROOT/backups"
LABEL="${1:-daily}"
KEEP_DAYS=14
cd "$ROOT"
mkdir -p "$DEST"

dc() { docker compose --project-directory "$ROOT" -f "$ROOT/compose.yaml" "$@"; }
file="$DEST/siparik-$(date +%Y%m%d-%H%M%S)-$LABEL-$$.sql.zst"

dc exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump -uroot \
  --single-transaction --quick --routines --triggers --events \
  --set-gtid-purged=OFF --databases "$MYSQL_DATABASE"' | zstd -q -T0 -19 -o "$file"

# A truncated dump has no completion marker; fail loudly instead of keeping it.
zstd -dc "$file" | tail -n 1 | grep -q "Dump completed" || {
    rm -f "$file"
    echo "backup incomplete" >&2; exit 1
}
echo "backup written: $file ($(du -h "$file" | cut -f1))"

find "$DEST" -name 'siparik-*.sql.zst' -mtime +"$KEEP_DAYS" -delete

remote="$(grep -E '^RCLONE_REMOTE=' .env | tail -1 | cut -d= -f2- | tr -d '"'"'"' ' || true)"
if [[ -n "$remote" ]] && command -v rclone >/dev/null; then
    rclone copy --config "$ROOT/rclone.conf" "$file" "$remote/" && echo "copied to $remote"
fi
