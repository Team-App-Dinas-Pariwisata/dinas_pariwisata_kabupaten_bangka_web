#!/usr/bin/env bash
# Applies database/migrations/*.sql in filename order, once each.
# Applied files are tracked in schema_migrations (filename + sha256).
#   migrate.sh             apply pending migrations
#   migrate.sh --baseline  record all files as applied without running them
#                          (use when the imported dump already contains them)
#   migrate.sh --status    list applied and pending files
set -Eeuo pipefail
trap 'echo "[migrate] FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
ROOT=/srv/siparik
cd "$ROOT"
dc() { docker compose --project-directory "$ROOT" -f "$ROOT/compose.yaml" "$@"; }

# Runs the mysql client inside the db container with credentials from its own env,
# so no password appears on the host command line.
sql() { dc exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot --batch --skip-column-names "$MYSQL_DATABASE"'; }

sql <<'SQL'
CREATE TABLE IF NOT EXISTS schema_migrations (
  filename   VARCHAR(255) NOT NULL PRIMARY KEY,
  checksum   CHAR(64)     NOT NULL,
  applied_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
SQL

applied="$(echo "SELECT filename, checksum FROM schema_migrations;" | sql)"
mode="${1:-apply}"
pending=0

shopt -s nullglob
for f in migrations/*.sql; do
    name="$(basename "$f")"
    sum="$(sha256sum "$f" | cut -d' ' -f1)"
    recorded="$(awk -F'\t' -v n="$name" '$1==n {print $2}' <<<"$applied")"

    if [[ -n "$recorded" ]]; then
        [[ "$recorded" == "$sum" ]] || echo "WARNING: $name changed after it was applied (edit a new migration instead)" >&2
        [[ "$mode" == "--status" ]] && echo "applied  $name"
        continue
    fi

    pending=$((pending + 1))
    case "$mode" in
    --status) echo "pending  $name" ;;
    --baseline)
        echo "INSERT INTO schema_migrations (filename, checksum) VALUES ('$name', '$sum');" | sql
        echo "baselined $name"
        ;;
    *)
        echo "applying $name"
        sql <"$f"
        echo "INSERT INTO schema_migrations (filename, checksum) VALUES ('$name', '$sum');" | sql
        ;;
    esac
done

[[ "$mode" == "apply" && $pending -eq 0 ]] && echo "no pending migrations"
exit 0
