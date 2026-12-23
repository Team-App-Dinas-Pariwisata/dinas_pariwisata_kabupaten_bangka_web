#!/usr/bin/env bash
# Build the image for a pushed commit on this VM, then deploy it.
# Started by the post-receive hook of /srv/siparik/repo.git; can be run by hand:
#   sudo -u deploy /srv/siparik/bin/release.sh [--build-only|--rebuild] <sha|branch>
#     --build-only  build the image but don't deploy (first install)
#     --rebuild     build even if the image exists (e.g. after changing NEXT_PUBLIC_*)
set -Eeuo pipefail
umask 027

ROOT=/srv/siparik
REPO="$ROOT/repo.git"
STATE="$ROOT/state"
KEEP_RELEASES=5
MODE=deploy
case "${1:-}" in --build-only | --rebuild)
    MODE="${1#--}"; shift
    ;;
esac
REF="${1:-}"

log() { printf '[release %s] %s\n' "$(date +%T)" "$*"; }

# Hooks run with GIT_DIR etc. pointing at the bare repo; don't leak them.
unset GIT_DIR GIT_WORK_TREE GIT_QUARANTINE_PATH GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

SHA="$(git --git-dir="$REPO" rev-parse --verify --quiet "${REF}^{commit}" || true)"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || {
    echo "usage: release.sh [--build-only|--rebuild] <sha|branch>"; exit 2
}

status_file="$STATE/release-$SHA.status"
echo running >"$status_file"
trap 'echo failed >"$status_file"; log "FAILED (see above)"' ERR

env_get() { { grep -E "^$1=" "$ROOT/.env" || true; } | tail -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }
IMAGE_REPO="$(env_get APP_IMAGE_REPO)"
[[ -n "$IMAGE_REPO" ]] || {
    echo "APP_IMAGE_REPO missing in $ROOT/.env"; exit 1
}

# One build at a time; later pushes wait their turn.
exec 8>"$STATE/build.lock"
log "waiting for build lock"
flock 8

if [[ "$MODE" != rebuild ]] && docker image inspect "$IMAGE_REPO:$SHA" >/dev/null 2>&1; then
    log "image $IMAGE_REPO:$SHA already built, skipping build"
else
    src="$(mktemp -d "$ROOT/build/src.XXXXXX")"
    trap 'rm -rf "$src"' EXIT
    git --git-dir="$REPO" archive "$SHA" | tar -x -C "$src"
    log "building $IMAGE_REPO:$SHA"
    # NEXT_PUBLIC_* values are compiled into the client bundle, so they are build args.
    # --pull refreshes base images so OS security fixes land on every release.
    nice -n 10 docker build --pull \
        --build-arg NEXT_PUBLIC_GA_ID="$(env_get NEXT_PUBLIC_GA_ID)" \
        --build-arg NEXT_PUBLIC_APP_URL="$(env_get NEXT_PUBLIC_APP_URL)" \
        --label org.opencontainers.image.revision="$SHA" \
        -t "$IMAGE_REPO:$SHA" "$src"
fi

if [[ "$MODE" == build-only ]]; then
    echo ok >"$status_file"
    log "built $IMAGE_REPO:$SHA (not deployed)"
    exit 0
fi

"$ROOT/bin/deploy.sh" deploy "$SHA"

# Keep the newest few release images for rollback (newest first in `docker image ls`).
# Never removes the live or previous release. Failures here don't fail the release.
{
    docker image ls "$IMAGE_REPO" --format '{{.Tag}}' |
        grep -E '^[0-9a-f]{40}$' |
        grep -v -e "$SHA" -e "$(cat "$STATE/previous_tag" 2>/dev/null || echo none)" |
        tail -n +"$KEEP_RELEASES" |
        while read -r tag; do docker image rm "$IMAGE_REPO:$tag" >/dev/null; done
} || true

echo ok >"$status_file"
log "release $SHA is live"
