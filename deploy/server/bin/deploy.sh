#!/usr/bin/env bash
# Si Parik deploy entrypoint. Installed at /srv/siparik/bin/deploy.sh (root-owned).
#
# Normally called by release.sh after a `git push production main` has built the
# image on this VM. Images are local (siparik/app:<sha>); if one is missing it is
# pulled, so a registry-based CI can call this too (SSH forced command supported).
# Admins can run it as the deploy user:
#   sudo -u deploy /srv/siparik/bin/deploy.sh <command> [sha]
#
# Commands:
#   prepare <sha>  sync config from the image, start only the database (first install)
#   deploy  <sha>  sync config, back up DB, migrate, roll out, verify, auto-rollback
#   rollback       redeploy the previous image (does not undo migrations)
#   status         show running services and current/previous tags
set -Eeuo pipefail
trap 'echo "[deploy] FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
umask 027

ROOT=/srv/siparik
STATE="$ROOT/state"
LOCK="$STATE/deploy.lock"

log() { printf '[deploy %s] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() {
    log "ERROR: $*"; exit 1
}

# Arguments come from SSH_ORIGINAL_COMMAND under the forced command, else from argv.
if [[ -n "${SSH_ORIGINAL_COMMAND:-}" ]]; then
    read -r -a ARGS <<<"$SSH_ORIGINAL_COMMAND"
else
    ARGS=("$@")
fi
CMD="${ARGS[0]:-}"
SHA="${ARGS[1]:-}"
[[ ${#ARGS[@]} -le 2 ]] || die "too many arguments"

cd "$ROOT"
[[ -f .env ]] || die "$ROOT/.env is missing"

# Only APP_IMAGE_REPO is read from .env here; everything else is for compose.
APP_IMAGE_REPO="$( (grep -E '^APP_IMAGE_REPO=' .env || true) | tail -1 | cut -d= -f2- | tr -d '"'"'"' ')"
[[ "$APP_IMAGE_REPO" =~ ^[a-z0-9][a-z0-9._/-]*$ ]] || die "APP_IMAGE_REPO in .env is invalid (e.g. siparik/app)"

# Use the local image if present, otherwise try a registry.
ensure_image() { docker image inspect "$1" >/dev/null 2>&1 || docker pull --quiet "$1" >/dev/null; }

compose() { docker compose --project-directory "$ROOT" -f "$ROOT/compose.yaml" "$@"; }

# Point the local :current tag (used by compose.yaml) at a release.
use_release() { docker tag "$APP_IMAGE_REPO:$1" "$APP_IMAGE_REPO:current"; }

require_sha() {
    [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "expected a full 40-character commit sha"
    APP_IMAGE="$APP_IMAGE_REPO:$SHA"
}

sync_bundle() {
    ensure_image "$APP_IMAGE" || die "image $APP_IMAGE not found locally or in a registry"
    local tmp cid
    tmp="$(mktemp -d)"
    cid="$(docker create "$APP_IMAGE")"
    docker cp "$cid:/deploy-bundle/." "$tmp/"
    docker rm "$cid" >/dev/null

    local caddy_before mysql_before
    caddy_before="$(sha256sum Caddyfile 2>/dev/null || true)"
    # First run: mysql/conf.d doesn't exist yet, so the hash must not fail.
    mysql_before="$( (cat mysql/conf.d/*.cnf 2>/dev/null || true) | sha256sum)"

    install -m 0644 "$tmp/compose.yaml" compose.yaml
    install -m 0644 "$tmp/Caddyfile" Caddyfile
    mkdir -p mysql/conf.d migrations
    rsync -a --delete --chmod=F644,D755 "$tmp/mysql/conf.d/" mysql/conf.d/
    rsync -a --delete --chmod=F644,D755 "$tmp/migrations/" migrations/
    rm -rf "$tmp"

    CADDY_CHANGED=0
    MYSQL_CHANGED=0
    [[ "$caddy_before" == "$(sha256sum Caddyfile)" ]] || CADDY_CHANGED=1
    [[ "$mysql_before" == "$(cat mysql/conf.d/*.cnf | sha256sum)" ]] || MYSQL_CHANGED=1
}

rollout() {
    log "starting app $APP_IMAGE"
    # Explicit returns: this runs inside an `if`, where `set -e` does not apply.
    compose up -d --remove-orphans --wait --wait-timeout 180 db app || return 1
    compose up -d caddy || return 1
    if [[ "${CADDY_CHANGED:-0}" == 1 ]]; then
        log "Caddyfile changed, reloading"
        compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile
    fi
    if [[ "${MYSQL_CHANGED:-0}" == 1 ]]; then
        log "NOTE: MySQL config changed. Apply it in a quiet window: docker compose restart db"
    fi
}

verify() {
    # Healthy container is checked by --wait; also check the public path through Caddy.
    local domain
    domain="$( (grep -E '^SITE_DOMAIN=' .env || true) | tail -1 | cut -d= -f2- | tr -d '"'"'"' ')"
    for _ in $(seq 1 20); do
        if curl -fsS --max-time 5 --resolve "$domain:443:127.0.0.1" "https://$domain/api/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 3
    done
    return 1
}

exec 9>"$LOCK"
flock -n 9 || die "another deploy is running"

case "$CMD" in
prepare)
    require_sha
    sync_bundle
    use_release "$SHA"
    compose up -d --wait --wait-timeout 180 db
    log "database is up. Import data, then run: $ROOT/bin/migrate.sh, then deploy $SHA"
    ;;

deploy)
    require_sha
    sync_bundle
    prev="$(cat "$STATE/current_tag" 2>/dev/null || true)"
    # db/caddy need a valid :current tag even before the new app starts.
    [[ -n "$prev" ]] || use_release "$SHA"
    compose up -d --wait --wait-timeout 180 db
    "$ROOT/bin/backup-db.sh" pre-deploy
    "$ROOT/bin/migrate.sh"
    use_release "$SHA"
    if rollout && verify; then
        [[ -n "$prev" && "$prev" != "$SHA" ]] && echo "$prev" >"$STATE/previous_tag"
        echo "$SHA" >"$STATE/current_tag"
        log "deployed $SHA"
    else
        log "new release did not become healthy"
        if [[ -n "$prev" && "$prev" != "$SHA" ]]; then
            log "rolling back to $prev"
            ensure_image "$APP_IMAGE_REPO:$prev" || true
            use_release "$prev"
            compose up -d --wait --wait-timeout 180 app || true
        fi
        compose logs --tail 80 app || true
        die "deploy of $SHA failed"
    fi
    ;;

rollback)
    prev="$(cat "$STATE/previous_tag" 2>/dev/null || true)"
    cur="$(cat "$STATE/current_tag" 2>/dev/null || true)"
    [[ "$prev" =~ ^[0-9a-f]{40}$ ]] || die "no previous release recorded"
    ensure_image "$APP_IMAGE_REPO:$prev" || die "image for $prev is gone; push that commit again"
    use_release "$prev"
    compose up -d --wait --wait-timeout 180 app
    echo "$prev" >"$STATE/current_tag"
    echo "$cur" >"$STATE/previous_tag"
    log "rolled back to $prev (database migrations were not reverted)"
    ;;

status)
    echo "current:  $(cat "$STATE/current_tag" 2>/dev/null || echo none)"
    echo "previous: $(cat "$STATE/previous_tag" 2>/dev/null || echo none)"
    compose ps
    ;;

*)
    die "usage: deploy <sha> | prepare <sha> | rollback | status"
    ;;
esac
