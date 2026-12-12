# cn-collie

[Collie](https://colliepwa.dev) — the phone PWA for [Herdr](https://herdr.dev) — running on an
operator Mac as a **tailnet-only** Docker stack. `https://<instance>.lab.gn.al` (today:
`https://workherdr.lab.gn.al` on the work Mac; a second instance, `klausherdr` on klaus, ran from
2026-11-11 until it was removed on 2026-12-12 in favour of
[cn-opencode](https://github.com/GonzaloAlvarez/cn-opencode)) reaches
the Herdr session on that Mac from a phone on the tailnet;
nothing exists on the LAN side, nothing is published on the Mac, and Collie's own device pairing is
the credential. One command brings it up:

```sh
./collie.sh workherdr
```

## Health checks first

```sh
./collie.sh --status          # or just ./collie.sh — status, then the usage
```

| Line | Healthy looks like | If not |
|---|---|---|
| `relay` | `launchd running pid N; listening on 127.0.0.1:48787` and `herdr: socket reachable` | `.state/relay.log`; `herdr status` must say `status: running`; re-run `./collie.sh <instance>` to re-render the agent |
| `containers` | six services `Up`, `collie` and `ts-collie` `(healthy)` | `docker compose -p cn-collie logs --tail=50 <svc>` |
| `tailnet` | `Running; node workherdr ip 100.64.0.x tags tag:svc` | `login needed → URL` means visit it; `tags NONE` means the tag was not granted at login — on the VPS `headscale nodes tag -i <id> -t tag:svc` |
| `bridge` | `{"ok":true,"version":"1.28.0…",…}` — the version the `updater` last installed (`./collie.sh --check` compares it with upstream) | Collie is not answering on `:8787`: `docker compose -p cn-collie logs collie` |
| `consul` | `passing` | `not registered` → the sidecar cannot reach `100.64.0.1:8500` (untagged node); `critical` → Consul's HTTP check from the VPS fails (bridge down or node unreachable) |
| `collie \|` rows | `✓ Collie is running`, `mux: herdr …` | the mux row tells you whether Herdr is reachable through the relay |

From anywhere on the tailnet (the work Mac goes through `cn-socksnode`):

```sh
curl -sI --socks5-hostname 127.0.0.1:1055 https://workherdr.lab.gn.al/api/health   # 200, LE wildcard
```

`https://home.lab.gn.al` → **Herdr sessions** lists every live instance with a green (passing) or red
(critical) dot. An instance that leaves the tailnet disappears from the list two minutes later.

## How it works

```
phone (Collie PWA, tailnet)
  │ https://workherdr.lab.gn.al         LE *.lab.gn.al, split DNS → 100.64.0.1
  ▼
traefik-lab (VPS, ts-infra)             consulcatalog: service collie-workherdr
  │ tailnet, ACL tag:infra → tag:svc:*  HTTP check GET http://workherdr.ts.gn.al:8787/api/health
  ▼
ts-collie sidecar (tag:svc) ─ netns ─┬─ collie  (bin/collie _exec-bridge, 0.0.0.0:8787)
                                     └─ consul-register (curl loop, every 60 s)
                                           │ HERDR_SOCKET_PATH=/run/herdr/herdr.sock (volume)
herdr-relay (socat, project bridge) ◄──────┘ UNIX-LISTEN → TCP host.docker.internal:48787
  │
  ▼ macOS
relay/herdr-relay.py (launchd agent) 127.0.0.1:48787 → ~/.config/herdr/herdr.sock → herdr server
```

Three facts explain the shape:

- **Collie dials Herdr only over a Unix socket, and Docker Desktop (4.80) cannot bind-mount a macOS
  Unix socket into a container** (docker/for-mac#483). The launchd agent that `collie.sh` renders runs
  a 100-line stdlib Python relay on loopback; the `herdr-relay` service turns that TCP port back into
  a socket on a volume Collie mounts. Herdr RPC is one connection per request (and one long-lived
  `events.subscribe` stream), so the relay forks per connection and propagates EOF both ways.
- **The Mac never joins the tailnet** (the `cn-socksnode` posture): the sidecar is the identity. With
  no auth key it prints the Headscale login URL and waits; `--advertise-tags=tag:svc` makes the node
  tagged at login (the operator owns the tag in `acl.hujson`), which is what lets `traefik-lab` reach
  it — `tag:infra → tag:svc:*` already exists, so no ACL change and no preauth key. The sidecar runs
  `tailscaled` + `tailscale up --timeout=0` directly instead of containerboot, whose 60 s login
  timeout restarts the container (new node key, new URL) every minute.
- **Collie binds `0.0.0.0` in the sidecar netns** (`COLLIE_ALLOW_NON_LOOPBACK_BIND=1`,
  `COLLIE_SKIP_SERVE=1`) because `traefik-lab` connects to the tailnet IP. The netns publishes no port
  to the Mac, so the tailnet ACL is the only way in; `COLLIE_PUBLIC_HOSTS`/`COLLIE_ALLOWED_ORIGINS`
  pin the Host and Origin to the lab name.

`~/dev` and `~/.claude` are mounted read-only at the same paths inside the container
(`OPERATOR_HOME`) so Herdr's pane folders, git repos and the Claude Code journals resolve for Collie's
Files, Changes and history screens. Collie is already remote shell access through Herdr; the mounts
expose nothing new. **Never widen this to the whole home**: Docker Desktop injects host file events
for every bind-mounted tree into its VM, and `~/Library`'s Spotlight churn blocked that injector for
60 s and killed the VM twice on 2026-10-31 (`FATAL: running fs: injecting event blocked for 60s` in
`~/Library/Containers/com.docker.docker/Data/log/vm/init.log`, an `oom_reaper` line right before).
A pane whose folder lives elsewhere still works; only its Files/Changes screens stay empty.

## First install

Prerequisites: Docker Desktop, Herdr running (`herdr status` → `status: running`), `python3`.
A Mac without Docker gets it headlessly, no dialogs: `brew install --cask docker`, then
`sudo /Applications/Docker.app/Contents/MacOS/install --accept-license --user=$USER` and
`open -g -a Docker`; `docker version` answers within seconds (klaus, 2026-11-11, engine 29.9.3).
A thoth-managed Mac already has this repo at `~/dev/cloudnet/cn-collie`.

1. Clone and bring it up:

   ```sh
   git clone git@github.com:GonzaloAlvarez/cn-collie.git ~/dev/cn-collie
   cd ~/dev/cn-collie && ./collie.sh workherdr      # instance name = tailnet node + lab subdomain
   ```

   This writes `.env` from `.env.example` (`INSTANCE`, `OPERATOR_HOME`, `HERDR_SOCKET_PATH`),
   installs the launchd agent `lab.gn.cn-collie.herdr-relay`, builds `cn-collie:<COLLIE_VERSION>`
   from the pinned GitHub release (sha256-verified) and starts the stack.

2. Log the node in. The script prints the Headscale URL; it is also in the logs and in `--status`:

   ```sh
   ./collie.sh --logs        # "To authenticate, visit: https://hs.gn.al/register/…"
   ```

   Open it as the operator Google account. The node appears as `workherdr` with `tag:svc`
   (`./collie.sh --status`; on the VPS `headscale nodes list` shows the Tags column). The sidecar
   waits as long as it takes: it runs `tailscaled` and an untimed `tailscale up` itself rather than
   containerboot, which kills the login after 60 s, restarts with a new URL every minute and pulls
   the netns out from under `collie`. A URL that Headscale expired is refreshed in place; `--status`
   always shows the current one.

3. Pair the phone (Tailscale on, on the tailnet):

   ```sh
   ./collie.sh --pair        # 8-character code + QR for https://workherdr.lab.gn.al
   ```

   Open the URL on the phone, enter the code, then **Add to Home Screen** and open Collie from the
   icon. Every request from then on carries the device token; an unpaired browser only ever sees the
   pair screen.

4. Optional — push notifications when an agent blocks on input:

   ```sh
   docker compose -p cn-collie exec collie collie push-keys   # writes VAPID keys to the config volume
   docker compose -p cn-collie restart collie
   ```

## Operations

| Task | Command |
|---|---|
| Status + help | `./collie.sh` |
| Follow logs (login URL, bridge) | `./collie.sh --logs` |
| Pair another phone | `./collie.sh --pair` |
| Revoke a device | `docker compose -p cn-collie exec collie collie devices list` / `… devices revoke <id>` |
| Update Collie | **automatic**: the `updater` service checks once a day after `UPDATE_HOUR` (04:00 local; a Mac asleep then runs it at the first check after waking) and moves to the latest stable release. Now: `./collie.sh --update`. What is available: `./collie.sh --check` (exit 10 = newer stable). Watch it: `docker compose -p cn-collie logs -f updater` |
| Pin or roll back Collie | `./collie.sh --update --to <version>` — the previous image is kept after every update, so the last version is an instant rollback |
| Stop everything | `./collie.sh --down` — stops the containers and the relay; keeps `ts_state` (no new login) and `collie_data` (pairings) |
| Forget the identity | `docker compose -p cn-collie down -v`, then delete the stale node on the VPS (`headscale nodes list` / `headscale nodes delete -i <id>`) |
| Remove an instance completely | On that Mac, after checking `INSTANCE` in `.env` (every instance shares the project name and the launchd label): `./collie.sh --down`; `docker volume rm cn-collie_ts_state cn-collie_herdr_sock cn-collie_collie_data` (identity and pairings, one-way); `docker image rm` every `cn-collie:*` tag and the untagged `docker:cli` layers its containers used, by name or id, never a prune; delete `.env` and `.state/`. On the VPS: the Consul service leaves by itself after two minutes; delete the node (`headscale nodes delete -i <id>`). Done for `klausherdr` on 2026-12-12 |
| After a Mac reboot | Docker Desktop restarts the containers (`unless-stopped`) and launchd restarts the relay; the watchdog recreates `collie`/`consul-register` if the sidecar came back under a new netns |
| Mac asleep | the node drops off; Consul marks the check critical and deregisters it after two minutes, so the Glance list shrinks; on wake the loop re-registers within 60 s |

### Updates

There is no Watchtower in this stack, for two reasons: the homelab runs one Watchtower per host and
this Mac is not an infrastructure host, and — decisive — `cn-collie:<version>` is **built here** from
the GitHub release tarball and never sits in a registry, so Watchtower would have nothing to compare.
The in-app **Update** banner does nothing useful either: the install is root-owned ("packaged"), so
`collie update` refuses by design.

`updater/collie-update.sh` is the release tracker instead, run by the `updater` service (same mounts
as the watchdog: the Docker socket and this directory at its real path) and by `./collie.sh --update`:

1. reads the latest **stable** release from `api.github.com/repos/AltanS/collie/releases/latest`
   (edge pre-releases never qualify) and checks it ships the `linux-arm64` tarball;
2. builds `cn-collie:<new>` with `docker compose build --pull collie` while the old image keeps
   serving — a failed build changes nothing;
3. flips `COLLIE_VERSION` in `.env`, recreates **only** `collie` (`--no-deps`, the sidecar netns stays),
   waits up to two minutes for the health check and for `/api/health` to report the new version;
4. on failure flips `.env` back and recreates `collie` on the previous image (kept for exactly this;
   older `cn-collie:*` images are pruned);
5. then `docker compose pull`s the registry images (`tailscale/tailscale:latest`, socat, curl,
   `docker:cli`) and `up -d`s them: compose recreates only what changed, and `collie` +
   `consul-register` follow `ts-collie` when the sidecar image changed (the node identity lives in
   `ts_state`, so no new login). The `updater` pulls its own image but does not recreate itself;
   the next `./collie.sh workherdr` does.

The phone PWA updates itself within a minute of the bridge moving (Collie's own mechanism). Collie ≥ 1.27
sends a daily anonymous install ping by default; this stack sets `COLLIE_TELEMETRY=0`.

## State, backup, restore

| Where | What | Loss means |
|---|---|---|
| volume `ts_state` | tailnet identity of `workherdr` | a new login URL and a stale node in Headscale to delete |
| volume `collie_data` | `state/`: `paired-devices.json`, push subscriptions, audit log; `config/`: `.env` with VAPID keys, operator TOMLs | pair the phone again, run `push-keys` again |
| volume `herdr_sock` | the relayed socket | nothing — recreated on start |
| `~/Library/LaunchAgents/lab.gn.cn-collie.herdr-relay.plist`, `.state/relay.log` | the Mac-side relay | `./collie.sh <instance>` re-renders it |

No backup pipeline: everything above is re-creatable in a minute and holds no data of its own.
Herdr's own state is Herdr's.

## Shared-infrastructure decisions

| Row | Decision |
|---|---|
| LAN DNS / LAN ingress / dynacat | **Skipped on purpose.** Tailnet-only: no Technitium or pfSense record, no `home.kaiser.lan` entry. On the LAN the name falls to the public wildcard and `traefik-public` answers 404. |
| Tailnet ingress | `consul-register` → `traefik-lab`; the LE wildcard already covers one label. |
| Policy | None needed: the node is `tag:svc` via `--advertise-tags`; `tag:infra → tag:svc:*` and `gonzaloab → tag:svc:*` exist. |
| Authentication | Collie device pairing only (always on; bearer token on every request). No Authentik forward-auth: Collie's API is called by the PWA itself and a session-expiry redirect would surface as 401s in the app. `COLLIE_TRUSTED_USER` stays unset — that header exists only behind `tailscale serve`. |
| Metrics / logs / probes | **Deliberately none** (operator decision). The Consul HTTP check and the Glance widget are the health surface. |
| Backups | None (see above). |
| Kauket | Nothing secret unless `COLLIE_AUTHKEY` is used; like `cn-socksnode`, not Kauket-managed. |
| Homepages | Glance **Herdr sessions** widget (`cn-root-docker/tailnet/glance/glance.yml`), dynamic over Consul; no dynacat row. |
| Resiliency | No `resiliency.yml` — the host is a Mac, not an `amun-docker` host. `collie.sh` is the setup; the stack's own watchdog handles netns drift. |
| Updates | No Watchtower (one per host, and a locally built image is invisible to it anyway): the stack's `updater` service tracks stable `AltanS/collie` releases and refreshes the registry images daily — see [Updates](#updates). |

## Troubleshooting

- **The phone only ever shows the pair screen / `403 device not paired`.** Expected for any device you
  did not pair. `./collie.sh --pair`, enter the code on that device. Pairing codes are rate-limited.
- **Sidecar loops on `requested tags [tag:svc] are invalid or not permitted` with `COLLIE_AUTHKEY` set.** A
  tagged preauth key already carries the tag and Headscale 0.29 rejects a node that also asks for it; the
  sidecar therefore passes `--advertise-tags` only on interactive logins. Mint keys with
  `headscale preauthkeys create --user 2 --tags tag:svc --expiration 1h` and use them within the hour
  (`authkey expired` otherwise); blank `COLLIE_AUTHKEY` afterwards, the identity lives in `ts_state`.
- **`tags NONE` in `--status` (node registered but untagged).** Headscale did not grant `tag:svc` at
  login. On the VPS: `headscale nodes list` for the id, then `headscale nodes tag -i <id> -t tag:svc`.
  Until then `traefik-lab` and Consul cannot reach the node (`consul: not registered`).
- **`bridge` answers but Collie says Herdr is unreachable.** The relay chain: `herdr status` on the Mac
  (server running? socket path matches `HERDR_SOCKET_PATH` in `.env`?), `.state/relay.log` (one
  warning per 30 s while the socket is missing), `lsof -nP -iTCP:48787 -sTCP:LISTEN`,
  `docker compose -p cn-collie logs herdr-relay`. A Herdr restart needs nothing: the relay connects per
  request.
- **`curl https://workherdr.lab.gn.al` returns 404.** You are not on the tailnet: the public wildcard
  lands on `traefik-public`. From the work Mac use `--socks5-hostname 127.0.0.1:1055`.
- **Files / Changes screens are empty.** `OPERATOR_HOME` in `.env` must be the home of the user
  running Herdr (`./collie.sh <instance>` rewrites it), and the pane's folder must sit under one of
  the two mounted trees (`~/dev`, `~/.claude`). Add another subtree as a third `:ro` line in
  `docker-compose.yml` — a subtree, never `$HOME` itself (see *How it works*).
- **Docker Desktop says "unable to start" / every `docker` command fails right after a change.**
  Look at the VM log named above for `FATAL: running fs`. That is the whole-home-mount failure; fix
  the mount, `fixdocker` (gear) to restart Docker Desktop, then recreate `collie` at once.
- **Renamed the instance.** The old node stays in Headscale and the old Consul service deregisters by
  itself after two minutes; delete the node by hand.
- **The instance is gone from the *Herdr sessions* widget and its URL does not answer after the Mac
  rebooted.** `docker ps` on that Mac says `Cannot connect to the Docker daemon`: Docker Desktop is not
  running. It does not start at login unless told to (`AutoStart: false` is Docker Desktop's default), so a
  reboot leaves the stack down until someone opens it — on 2026-12-11 the former `klausherdr` instance had
  been away for six days after klaus's reboot of 2026-12-05, while Herdr and the launchd relay were fine. `open -g -a Docker`
  (works over ssh) is the whole fix: the six containers return by their restart policy, the node keeps
  its identity in `ts_state`, `./collie.sh --status` shows `consul : passing` within about two minutes
  and the widget lists the instance again; paired devices stay paired. For the first seconds the URL
  answers 404 until `traefik-lab` has the route. Making Docker Desktop start at login closes the gap
  (on klaus, at the price of its VM competing with the local LLM server for memory): set `AutoStart` in
  its settings, or install a `RunAtLoad` launchd agent that runs `open -g -a Docker`, as `cn-opencode`'s
  entry script does.
- **`containers : down` and `docker ps -a` shows no `cn-collie-*` at all, but the three volumes exist.** Something
  removed the containers host-wide — on 2026-11-18 a cleanup in another project ran `docker stop $(docker ps -q)`
  followed by `docker container prune -f`, which also took cn-socksnode and cn-obsnotes with it. `./collie.sh
  <instance>` restores the stack as it was: `ts_state` keeps the node (no new login), `collie_data` keeps the
  pairings, and the `updater` runs its daily check on start. Clean up by compose project, never globally, on a
  Mac that hosts these stacks.
- **After a Docker Desktop restart the URL answers but Collie is "down" in Consul.** Give the watchdog
  ~30 s: it recreates `collie` and `consul-register` once the sidecar has a new netns.
- **`[surface] could not register as a hook target … EROFS` (or `EACCES`) in the bridge log.** Expected. Collie
  registers itself under `~/.local/state/collie/hook-targets` for agent beacons from Claude Code
  hooks on the *same* machine; the Mac home is read-only in the container and the hooks run on the
  Mac anyway, so the beacon path cannot work here. Everything else (dashboard, replies, keys, Files,
  history) is unaffected.
- **`depends_on` is `service_started`, not `service_healthy`.** On purpose: the sidecar stays
  unhealthy until the operator finishes the login, and the dependents only need its netns. The
  bridge serves immediately; `consul-register` keeps retrying until the node has a tailnet address.

## Files

| Path | Purpose |
|---|---|
| `collie.sh` | operator entry point: bring-up, status, pair, logs, check, update, down |
| `docker-compose.yml` | `ts-collie`, `herdr-relay`, `collie`, `consul-register`, `ts-collie-watchdog`, `updater` (comments explain each choice) |
| `Dockerfile` | `debian:bookworm-slim` + the pinned `AltanS/collie` release tarball for the build arch, sha256-verified, root-owned under `/opt/collie` |
| `relay/herdr-relay.py` | Mac-side loopback TCP → Herdr Unix socket relay (stdlib, Python ≥ 3.9); `--check` probes the socket |
| `updater/collie-update.sh` | release tracker: latest stable Collie → build → swap → verify → roll back; registry image refresh (POSIX sh, runs in the `updater` container and from `collie.sh`) |
| `.env.example` | every variable with its reason; `.env` is written by `collie.sh` and gitignored |
| `.state/` | relay log (gitignored) |

## License

GNU GPL v3 © 2026 Gonzalo Alvarez
