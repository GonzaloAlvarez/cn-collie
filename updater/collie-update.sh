#!/bin/sh
# cn-collie/updater/collie-update.sh — keep the locally built Collie image on the latest
# stable AltanS/collie release, and the stack's registry images fresh.
#
#   collie-update.sh --check          running vs latest stable; exit 0 = current, 10 = update available
#   collie-update.sh                  update Collie when a newer stable release exists
#   collie-update.sh --to <version>   build and switch to that exact release (downgrades too)
#   collie-update.sh --sidecars       also pull the registry images and recreate what changed
#   collie-update.sh --auto           what the `updater` service runs daily: update + --sidecars
#
# Why not Watchtower: cn-collie:<version> is built here from the GitHub release tarball and
# never sits in a registry, so Watchtower has nothing to compare; the in-app `collie update`
# refuses as well (root-owned "packaged" install, by design). This script is the release
# tracker instead: it reads the latest STABLE release (/releases/latest excludes edge
# pre-releases), builds the image under the NEW tag while the old one keeps serving, flips
# COLLIE_VERSION in .env, recreates only `collie`, waits for /api/health to report the new
# version and rolls back to the previous image when it does not. One previous image is kept.
#
# Runs on the Mac (./collie.sh --update) and inside the `updater` container (docker:cli,
# Alpine busybox): POSIX sh only — no bash, no GNU sed -i, no sort -V.
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$HERE"
PROJECT=cn-collie
REPO=AltanS/collie
COMPOSE="docker compose -p $PROJECT"
ENV_FILE=.env
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-120}

log() { printf '%s [updater] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,10p' "$0" | sed -e 's/^# \{0,1\}//'; }

cfg() { sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -1; }

# env_set KEY VALUE — rewrite .env through a temp file (BSD and busybox sed disagree on -i).
env_set() {
  key=$1 value=$2 tmp="$ENV_FILE.tmp.$$"
  if grep -q "^${key}=" "$ENV_FILE"; then
    sed "s|^${key}=.*|${key}=${value}|" "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  mv "$tmp" "$ENV_FILE"
}

plat() {
  case "$(uname -m)" in
    arm64|aarch64) echo linux-arm64 ;;
    x86_64|amd64)  echo linux-x64 ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
}

# Newest non-draft, non-prerelease release: edge builds never qualify.
latest_release_json() {
  curl -fsSL -m 30 -H 'Accept: application/vnd.github+json' -H 'User-Agent: cn-collie-updater' \
    "https://api.github.com/repos/$REPO/releases/latest"
}
json_tag() { grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/.*"v\{0,1\}\([^"]*\)"$/\1/'; }
json_has_asset() { grep -q "\"name\": *\"$1\""; }

running_version() {
  docker exec "${PROJECT}-collie-1" curl -fsS http://127.0.0.1:8787/api/health 2>/dev/null \
    | grep -o '"version":"[^"]*"' | sed 's/.*:"\([^"+]*\).*/\1/'
}

build_image() {
  log "building cn-collie:$1 from release v$1 ($(plat)); the running image keeps serving"
  # The shell variable wins over .env, so the new tag is built while .env still names the old one.
  COLLIE_VERSION=$1 $COMPOSE build --pull collie
}

# Recreate `collie` on an already built image; --no-deps keeps the sidecar netns in place.
swap_to() {
  env_set COLLIE_VERSION "$1"
  $COMPOSE up -d --no-deps collie
}

wait_healthy() {
  waited=0 st=starting
  while [ "$waited" -lt "$HEALTH_TIMEOUT" ]; do
    st=$(docker inspect "${PROJECT}-collie-1" --format '{{.State.Health.Status}}' 2>/dev/null || echo missing)
    if [ "$st" = healthy ]; then
      v=$(running_version || true)
      [ "$v" = "$1" ] && return 0
      log "bridge is healthy but reports version '${v:-?}' (expected $1)"
      return 1
    fi
    if [ "$st" = unhealthy ]; then log "bridge container is unhealthy"; return 1; fi
    sleep 5; waited=$((waited + 5))
  done
  log "no healthy bridge after ${HEALTH_TIMEOUT}s (last status: $st)"
  return 1
}

# Keep the new and the previous image; drop any older cn-collie:<tag>.
prune_images() {
  docker images cn-collie --format '{{.Tag}}' | while read -r t; do
    if [ "$t" != "$1" ] && [ "$t" != "$2" ]; then
      log "removing old image cn-collie:$t"
      docker image rm "cn-collie:$t" >/dev/null 2>&1 || true
    fi
  done
}

update_collie() {
  current=$(cfg COLLIE_VERSION)
  [ -n "$current" ] || die "COLLIE_VERSION missing in $ENV_FILE"
  json=""
  if [ -n "$1" ]; then
    target=$1
  else
    json=$(latest_release_json) || die "GitHub API unreachable; still on $current"
    target=$(printf '%s' "$json" | json_tag)
    [ -n "$target" ] || die "could not read the latest release tag; still on $current"
  fi
  if [ "$target" = "$current" ]; then
    log "Collie $current is the latest stable release"
    return 0
  fi
  if [ -n "$json" ] && ! printf '%s' "$json" | json_has_asset "collie-${target}-$(plat).tar.gz"; then
    log "release v$target has no $(plat) tarball (yet); staying on $current"
    return 0
  fi
  log "Collie $current -> $target"
  build_image "$target" || die "build of cn-collie:$target failed; .env untouched, still on $current"
  swap_to "$target"
  if wait_healthy "$target"; then
    log "Collie $target is serving; cn-collie:$current kept for rollback (./collie.sh --update --to $current)"
    prune_images "$target" "$current"
    return 0
  fi
  log "rolling back to $current"
  swap_to "$current"
  if wait_healthy "$current"; then
    log "rollback OK: Collie $current is serving again"
  else
    log "ROLLBACK FAILED: inspect '$COMPOSE ps' and 'docker logs ${PROJECT}-collie-1'"
  fi
  return 1
}

check() {
  current=$(cfg COLLIE_VERSION)
  json=$(latest_release_json) || die "GitHub API unreachable"
  latest=$(printf '%s' "$json" | json_tag)
  live=$(running_version || true)
  if [ "$latest" = "$current" ]; then
    echo "collie: $current is the latest stable release (bridge reports ${live:-not answering})"
    return 0
  fi
  echo "collie: $current -> $latest available (bridge reports ${live:-not answering}); run ./collie.sh --update"
  return 10
}

# Registry images of the stack. compose recreates only services whose image changed and
# their netns dependents (collie, consul-register follow ts-collie). The updater is pulled
# but not recreated here so it does not kill itself mid-run; ./collie.sh <name> picks it up.
pull_sidecars() {
  log "pulling the stack's registry images"
  $COMPOSE pull --ignore-pull-failures --quiet ts-collie herdr-relay consul-register ts-collie-watchdog updater || true
  $COMPOSE up -d ts-collie herdr-relay collie consul-register ts-collie-watchdog
}

mode=update target="" sidecars=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check)    mode=check ;;
    --to)       shift; target=${1:?--to needs a version} ;;
    --sidecars) sidecars=1 ;;
    --auto)     sidecars=1 ;;
    -h|--help)  usage; exit 0 ;;
    *)          usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done
[ -f "$ENV_FILE" ] || die "no $ENV_FILE in $HERE — run ./collie.sh <instance> first"

case "$mode" in
  check)
    check
    ;;
  update)
    rc=0
    update_collie "$target" || rc=$?
    if [ "$sidecars" = 1 ]; then pull_sidecars; fi
    exit "$rc"
    ;;
esac
