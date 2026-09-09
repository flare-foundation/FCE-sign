# Exposing the local proxy (cloudflared)

Flare's TEE infrastructure delivers instructions over HTTPS, so a locally-run
ext-proxy needs a public URL. Only the `--simulated` flow needs this — a
devops-hosted proxy already has one.

**`start-services.sh` does it for you.** When `SIMULATED_TEE=true` it starts the
tunnel *before* any other container, reads the URL, and writes it to `.env` and
`.env.local.<chain>`. `stop-services.sh` stops it *last*, after the stack.

```bash
bash ./scripts/use-chain.sh coston2 go --simulated
bash ./scripts/start-services.sh      # tunnel first, then redis + ext-proxy + extension-tee
```

Live mode never touches the tunnel — `EXT_PROXY_URL` must already be reachable.

## The shared container

The tunnel is defined in [`docker-compose.cloudflared.yaml`](../docker-compose.cloudflared.yaml)
under compose project **`tunnel`**, not this extension's project. Compose
identifies a container by project + service name, so every extension's copy
addresses the *same* container: the first `up -d` creates it, later ones find it
running and adopt its URL.

That file must stay **byte-identical** across extensions. Compose compares the
resolved service config to decide reuse-vs-recreate, so a differing
`TUNNEL_TARGET` mints a new URL for everyone.

| Situation | What `start-services.sh` does |
|---|---|
| `CHAIN=local` | Skips it — the devnet proxy is on localhost. `--tunnel` overrides |
| No tunnel, `SIMULATED_TEE=true` | Starts it, waits for the URL, writes `EXT_PROXY_URL` |
| Tunnel already running | Reuses it and adopts its URL — never restarts it |
| `SIMULATED_TEE=false` | Leaves it alone, unless `--tunnel` |
| `--local` (host Go proxy on 6664) | Own project `tunnel-local`, so the shared URL is untouched |

The target is host port **`6674`**, which `docker-compose.yaml` maps to the proxy
container's `6664`.

## Manual

```bash
docker compose -f docker-compose.cloudflared.yaml up -d
docker compose -f docker-compose.cloudflared.yaml logs cloudflared \
  | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1
```

Stop with `down`. Both `start-services.sh --tunnel` and `stop-services.sh --tunnel`
force the tunnel up or down in live mode.

## The URL is written on-chain at registration

`EXT_PROXY_URL` only steers your local scripts. Flare's infra delivers to the URL
stored in the `MachineManager`, written once when `post-build.sh` registers the
machine — it is **not** rewritten for an already-registered machine. So a rotated
URL looks exactly like a dead TEE: the chain leg succeeds and every poll times out.

```bash
./scripts/update-tee-url.sh            # defaults to EXT_PROXY_URL from .env
```

Calls `MachineManager.updateTeeMachineSettings` directly — no attestation, one
transaction, ledger untouched. A full re-registration would trip
`ChallengeExpired` on a long-running TEE. This is the strongest argument for a
stable hostname.

## Making the URL stable

| Option | Cost | Result |
|---|---|---|
| Don't restart the tunnel | free | The quick-tunnel URL holds; the app stack can restart freely |
| Named cloudflared tunnel | free account + a domain | Permanent hostname |

Named tunnel: Zero Trust → Networks → Tunnels → *Create a tunnel* → Cloudflared,
add a public hostname pointing at `http://host.docker.internal:6674`, then put the
token in `.env` as `TUNNEL_ARGS=run --token eyJ...` and set `EXT_PROXY_URL` to that
hostname. `sync_tunnel` detects `TUNNEL_ARGS` and skips URL discovery.

## Know this

| | |
|---|---|
| A quick tunnel's URL changes on every start | Restarting it strands the on-chain machine record |
| Stopping it rotates the URL for every extension behind it | `stop-services.sh` does this whenever `SIMULATED_TEE=true` |
| It starts fine with nothing behind it | It just 502s until the containers are up |
| `--force-recreate` on the stack briefly kills the origin | A 502 mid-run usually means the proxy is being recreated |
