#!/usr/bin/env bash
# cn-collie — Collie (the Herdr phone client) as a tailnet-only Docker stack on this Mac.
#
#   ./collie.sh              status, then this help
#   ./collie.sh <instance>   bring up (or refresh) the stack as <instance>: installs the
#                            Mac-side Herdr relay (launchd), builds the pinned Collie image,
#                            starts the Tailscale sidecar and prints the Headscale login URL
#                            the first time. Result: https://<instance>.lab.gn.al, tailnet only.
#   ./collie.sh --status     relay, containers, tailnet node (name/ip/tags), bridge, Consul
#   ./collie.sh --pair       print a pairing code (+ QR) for a phone
#   ./collie.sh --logs       follow the sidecar + bridge logs (the login URL shows up here)
#   ./collie.sh --check      running Collie vs the latest stable release (exit 10 = update available)
#   ./collie.sh --update     update Collie + the stack's registry images now (the `updater`
#                            service does the same once a day); --update --to <ver> pins/rolls back
#   ./collie.sh --down       stop the stack and the relay; keeps the tailnet identity + pairings
set -euo pipefail
cd "$(dirname "$0")"
HERE=$(pwd -P)

PROJECT=cn-collie
LABEL=lab.gn.cn-collie.herdr-relay
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
STATE_DIR="$HERE/.state"
COMPOSE=(docker compose -p "$PROJECT")

usage() { sed -n '2,15p' "$0" | sed -e 's/^# \{0,1\}//'; }
say()   { printf '[cn-collie] %s\n' "$*"; }
die()   { printf '[cn-collie] %s\n' "$*" >&2; exit 1; }

# Config read from .env WITHOUT sourcing it: Herdr exports HERDR_SOCKET_PATH into its own
# panes, and sourcing a fresh .env (empty value) would clobber it and make `herdr status`
# report no server. Compose reads .env by itself; the script only needs these few values.
INSTANCE="" LAB_DOMAIN=lab.gn.al RELAY_PORT=48787 INFRA_VPS_TAILNET_IP=100.64.0.1 COLLIE_VERSION="" CFG_SOCKET=""
cfg() { sed -n "s/^$1=//p" .env 2>/dev/null | tail -1; }
load_env() {
  [ -f .env ] || return 0
  INSTANCE=$(cfg INSTANCE)
  LAB_DOMAIN=$(cfg LAB_DOMAIN);                 LAB_DOMAIN=${LAB_DOMAIN:-lab.gn.al}
  RELAY_PORT=$(cfg RELAY_PORT);                 RELAY_PORT=${RELAY_PORT:-48787}
  INFRA_VPS_TAILNET_IP=$(cfg INFRA_VPS_TAILNET_IP); INFRA_VPS_TAILNET_IP=${INFRA_VPS_TAILNET_IP:-100.64.0.1}
  COLLIE_VERSION=$(cfg COLLIE_VERSION)
  CFG_SOCKET=$(cfg HERDR_SOCKET_PATH)
}

# env_set KEY VALUE — upsert a line in .env (values here are names and paths, never '|').
env_set() {
  local key=$1 value=$2
  if grep -q "^${key}=" .env; then
    sed -i '' -e "s|^${key}=.*|${key}=${value}|" .env
  else
    printf '%s=%s\n' "$key" "$value" >> .env
  fi
}

ts_json() { "${COMPOSE[@]}" exec -T ts-collie tailscale status --json 2>/dev/null || true; }

# ts_field <python expression over d> — one value out of `tailscale status --json`, or "".
ts_field() {
  local json; json=$(ts_json)
  [ -n "$json" ] || return 0
  printf '%s' "$json" | python3 -I -c "
import json, sys
d = json.load(sys.stdin)
try:
    v = $1
except Exception:
    v = ''
print(v if v is not None else '')
" 2>/dev/null || true
}

# ── relay (launchd agent on the Mac) ─────────────────────────────────────────
relay_python() {
  if [ -x /usr/bin/python3 ] && /usr/bin/python3 -c 'import asyncio' >/dev/null 2>&1; then
    echo /usr/bin/python3
  else
    command -v python3
  fi
}

relay_install() {
  local py; py=$(relay_python)
  mkdir -p "$STATE_DIR" "$(dirname "$PLIST")"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$py</string>
    <string>$HERE/relay/herdr-relay.py</string>
    <string>--listen</string><string>127.0.0.1:$RELAY_PORT</string>
    <string>--socket</string><string>$CFG_SOCKET</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$STATE_DIR/relay.log</string>
  <key>StandardErrorPath</key><string>$STATE_DIR/relay.log</string>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  launchctl kickstart -k "gui/$(id -u)/$LABEL"
  say "relay: launchd agent $LABEL → 127.0.0.1:$RELAY_PORT → $CFG_SOCKET"
}

relay_remove() {
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  rm -f "$PLIST"
  say "relay: launchd agent removed"
}

relay_status() {
  local state pid listen
  state=$(launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '/^\tstate = /{print $3}' || true)
  pid=$(launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}' || true)
  if [ -z "$state" ]; then
    echo "  relay      : not installed (run ./collie.sh <instance>)"
    return 0
  fi
  listen=$(lsof -nP -iTCP:"$RELAY_PORT" -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $9}' | sort -u | tr '\n' ' ')
  echo "  relay      : launchd $state${pid:+ pid $pid}; listening on ${listen:-nothing}"
  if [ -n "$CFG_SOCKET" ]; then
    if python3 -I relay/herdr-relay.py --check --socket "$CFG_SOCKET" >/dev/null 2>&1; then
      echo "  herdr      : socket reachable ($CFG_SOCKET)"
    else
      echo "  herdr      : socket NOT reachable ($CFG_SOCKET) — is herdr running?"
    fi
  fi
}

# ── commands ─────────────────────────────────────────────────────────────────
status() {
  load_env
  if [ -z "${INSTANCE:-}" ]; then
    say "no instance configured yet — run ./collie.sh <instance> (for example: ./collie.sh workherdr)"
    return 0
  fi
  echo "cn-collie instance '$INSTANCE' → https://$INSTANCE.$LAB_DOMAIN (tailnet only)"
  relay_status
  local ps; ps=$("${COMPOSE[@]}" ps --format '{{.Service}}={{.Status}}' 2>/dev/null | tr '\n' ' ' || true)
  echo "  containers : ${ps:-down}"
  local backend ip tags url
  backend=$(ts_field "d['BackendState']")
  if [ -z "$backend" ]; then
    echo "  tailnet    : sidecar not running"
  else
    ip=$(ts_field "d['Self']['TailscaleIPs'][0]")
    tags=$(ts_field "','.join(d['Self'].get('Tags') or [])")
    url=$(ts_field "d.get('AuthURL') or ''")
    echo "  tailnet    : $backend; node $(ts_field "d['Self']['HostName']") ip ${ip:-?} tags ${tags:-NONE}"
    [ -n "$url" ] && echo "               login needed → $url"
    [ -n "$backend" ] && [ "$backend" = Running ] && [ -z "$tags" ] \
      && echo "               WARNING: node is untagged; traefik-lab cannot reach it. On the VPS: headscale nodes tag -i <id> -t tag:svc"
  fi
  local health; health=$("${COMPOSE[@]}" exec -T collie curl -fsS http://127.0.0.1:8787/api/health 2>/dev/null || true)
  echo "  bridge     : ${health:-not answering}"
  local consul
  consul=$("${COMPOSE[@]}" exec -T consul-register curl -fsS "http://$INFRA_VPS_TAILNET_IP:8500/v1/health/checks/collie-$INSTANCE" 2>/dev/null \
    | python3 -I -c 'import json,sys; c=json.load(sys.stdin); print(", ".join(x["Status"] for x in c) or "not registered")' 2>/dev/null || true)
  echo "  consul     : ${consul:-unreachable}"
  if "${COMPOSE[@]}" exec -T collie collie status >/dev/null 2>&1; then
    "${COMPOSE[@]}" exec -T collie collie status 2>/dev/null | sed -e 's/^/  collie     | /' | head -n 8
  fi
}

up() {
  local name=$1
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || die "instance name must be a DNS label (lowercase letters, digits, '-'): $name"
  [ "$(uname -s)" = Darwin ] || die "this stack targets macOS + Docker Desktop; on Linux run Collie natively (see README)"
  for cmd in docker herdr python3 launchctl; do command -v "$cmd" >/dev/null || die "missing command: $cmd"; done
  [ -f .env ] || { cp .env.example .env; say "created .env from .env.example"; }
  load_env

  local hs; hs=$(herdr status 2>&1 || true)
  printf '%s' "$hs" | grep -q 'status: running' || die "herdr server is not running on this Mac — start herdr first (herdr status)"
  local sock; sock=$(printf '%s' "$hs" | awk '/^ *socket:/{print $2}')
  [ -S "$sock" ] || die "herdr reports socket '$sock' but it is not a socket"

  if [ -n "${INSTANCE:-}" ] && [ "$INSTANCE" != "$name" ]; then
    say "WARNING: instance changes '$INSTANCE' → '$name'; the old tailnet node stays in Headscale until you delete it"
    say "         (ssh hs.gn.al 'docker exec cloudnet-headscale-1 headscale nodes list' / 'headscale nodes delete -i <id>')"
  fi
  env_set INSTANCE "$name"
  env_set OPERATOR_HOME "$HOME"
  env_set HERDR_SOCKET_PATH "$sock"
  load_env

  relay_install
  say "docker compose up -d --build (image cn-collie:${COLLIE_VERSION})"
  "${COMPOSE[@]}" up -d --build

  say "waiting for the tailscale sidecar…"
  local backend=""
  for _ in $(seq 1 30); do
    backend=$(ts_field "d['BackendState']")
    [ -n "$backend" ] && break
    sleep 1
  done
  if [ "$backend" != Running ]; then
    # the AuthURL appears a few seconds after BackendState flips to NeedsLogin
    local url=""
    for _ in $(seq 1 20); do
      url=$(ts_field "d.get('AuthURL') or ''")
      [ -n "$url" ] && break
      sleep 1
    done
    [ -n "$url" ] || url=$("${COMPOSE[@]}" logs --no-color ts-collie 2>/dev/null | grep -oE 'https://[^ ]+/register/[A-Za-z0-9_-]+' | tail -1 || true)
    echo
    say "LOGIN NEEDED — open this URL (Google OIDC, the operator account) to register '$name' as tag:svc:"
    say "  ${url:-(not printed yet — run: ${COMPOSE[*]} logs -f ts-collie)}"
    say "follow along with: ${COMPOSE[*]} logs -f ts-collie"
    say "then re-run ./collie.sh --status; the stack finishes starting on its own once the node is authenticated."
  fi
  echo
  status
  echo
  say "next: ./collie.sh --pair  → enter the code at https://$name.$LAB_DOMAIN on the phone (tailnet on)"
}

pair() {
  load_env
  [ -n "${INSTANCE:-}" ] || die "no instance configured — run ./collie.sh <instance> first"
  "${COMPOSE[@]}" exec collie collie pair "$@"
}

logs() { "${COMPOSE[@]}" logs -f ts-collie collie; }

down() {
  "${COMPOSE[@]}" down
  relay_remove
  say "stopped; volumes kept (tailnet identity, pairings). Remove them with: ${COMPOSE[*]} down -v"
}

case "${1:-}" in
  "")          status; echo; usage ;;
  --status)    status ;;
  --pair)      shift; pair "$@" ;;
  --logs)      logs ;;
  --check)     exec updater/collie-update.sh --check ;;
  --update)    shift; exec updater/collie-update.sh --sidecars "$@" ;;
  --down)      down ;;
  -h|--help)   usage ;;
  --*)         echo "unknown flag: $1" >&2; usage >&2; exit 2 ;;
  *)           up "$1" ;;
esac
