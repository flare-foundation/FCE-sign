#!/usr/bin/env bash
# start-services.sh [--chain <chain>] [--local] — run redis + ext-proxy + extension-tee.
# Docker Compose by default (+ docker-compose.<chain>.yaml); --local runs them as Go processes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/chain-env.sh"   # chain table: CHAINS, valid_chain, chain_id_for

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[start-services]${NC} $*"; }
die()  { echo -e "${RED}[start-services] ERROR:${NC} $*" >&2; exit 1; }

# write_kv <file> <key> <value> — replace or append KEY=VALUE.
write_kv() {
    local f="$1" k="$2" v="$3"
    [[ -f "$f" ]] || return 0
    if grep -q "^$k=" "$f"; then
        sed -i.bak "s|^$k=.*|$k=$v|" "$f" && rm -f "$f.bak"
    else
        printf '%s=%s\n' "$k" "$v" >> "$f"
    fi
}

USE_LOCAL=false
USE_TUNNEL=false
CHAIN_ARG=""
# Prints this script's own header block, so --help can never drift from it.
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --local) USE_LOCAL=true; shift ;;
        --tunnel) USE_TUNNEL=true; shift ;;
        --chain) [[ $# -ge 2 ]] || die "--chain requires a value (${CHAINS// /|})"
                 CHAIN_ARG="$2"; shift 2 ;;
        --chain=*) CHAIN_ARG="${1#--chain=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

if [[ -f "$PROJECT_DIR/.env" ]]; then
    set -a
    source "$PROJECT_DIR/.env"
    set +a
fi

# Dockerfiles build GOARCH=amd64; without this an arm64 host pulls arm64 bases
# and the container dies with "exec format error". A user's own value wins.
export DOCKER_DEFAULT_PLATFORM="${DOCKER_DEFAULT_PLATFORM:-linux/amd64}"

# Chain precedence: an explicit --chain wins; otherwise use CHAIN from .env
# (set by use-chain.sh); otherwise fall back to the LOCAL_MODE default below.
CHAIN="${CHAIN_ARG:-${CHAIN:-}}"

EXTENSION_ID="${EXTENSION_ID:-}"
# Per-clone proxy key, persisted so the proxy id stays stable across restarts.
if [[ -z "${PROXY_PRIVATE_KEY:-}" ]]; then
    PROXY_PRIVATE_KEY=$(openssl rand -hex 32) || die "openssl is required to generate PROXY_PRIVATE_KEY"
    write_kv "$PROJECT_DIR/.env" PROXY_PRIVATE_KEY "$PROXY_PRIVATE_KEY"
    log "Generated a PROXY_PRIVATE_KEY into .env (local proxy signing identity)."
fi
export PROXY_PRIVATE_KEY
LOCAL_MODE="${LOCAL_MODE:-true}"
LANGUAGE="${LANGUAGE:-go}"

[[ -n "$CHAIN" ]] || { resolve_chain_default; }
valid_chain "$CHAIN" || die "Unknown --chain value: $CHAIN (valid: ${CHAINS// /, })"
resolve_chain "$CHAIN"
# tee-proxy tag for this chain; the compose image tag and the build arg both read it.
PROXY_VERSION="${PROXY_VERSION:-$(sed -nE 's/^ARG TEE_PROXY_VERSION=//p' "$PROJECT_DIR/proxy/Dockerfile" | head -1)}"
export PROXY_VERSION

CONFIG_FILE="$CHAIN_CONFIG_DIR/extension.env"
if [[ -f "$CONFIG_FILE" ]]; then
    source "$CONFIG_FILE"
fi
EXTENSION_ID="${EXTENSION_ID:-}"
# compose interpolates $CHAIN into the env_file path, so it must be exported.
export CHAIN

SIMULATED_TEE="${SIMULATED_TEE:-true}"
if [[ "$SIMULATED_TEE" == "true" ]]; then
    SOURCE_ENV_FILE="$PROJECT_DIR/.env.local.$CHAIN"
else
    SOURCE_ENV_FILE="$PROJECT_DIR/.env.$CHAIN"
fi
# MODE follows SIMULATED_TEE so the tooling and the container cannot disagree.
[[ "$SIMULATED_TEE" == "true" ]] && MODE="${MODE:-1}" || MODE="${MODE:-0}"
export MODE

# Discovery is driven by <LANGUAGE>/language.env; no hardcoded list here.
# docker-compose.yaml reads EXTENSION_DOCKERFILE by interpolation.
source "$SCRIPT_DIR/lib/language.sh"
load_language "$PROJECT_DIR" "$LANGUAGE" || die "could not resolve LANGUAGE"

# --local builds and runs Go binaries in-process, so it cannot serve another language.
if [[ "$USE_LOCAL" == "true" && "$LANGUAGE" != "go" ]]; then
    die "--local only supports LANGUAGE=go (got '$LANGUAGE').
  Use Docker Compose mode instead: ./scripts/start-services.sh --chain $CHAIN"
fi

[[ -n "$EXTENSION_ID" ]] || die "EXTENSION_ID not set. Run pre-build.sh first or set it manually."

log "Chain:        $CHAIN"
log "Extension ID: $EXTENSION_ID"
log "Local mode:   $LOCAL_MODE"
log "Language:     $LANGUAGE ($EXTENSION_DOCKERFILE)"

# --- Docker Compose mode (default) ---
# Synced first so EXT_PROXY_URL is public before post-build.sh registers it.
TUNNEL_ACTIVE=false
sync_tunnel() {
    local cf_compose="$PROJECT_DIR/docker-compose.cloudflared.yaml"
    local -a proj=(docker compose)   # no -p → project "tunnel", from the compose file
    [[ -f "$cf_compose" ]] || die "$cf_compose not found — see docs/cloudflared.md"

    if [[ "$USE_LOCAL" == "true" ]]; then
        # Host Go proxy is on 6664: a different origin would recreate the shared
        # tunnel and rotate everyone's URL, so local mode gets its own project.
        proj+=(-p tunnel-local)
        export TUNNEL_TARGET="http://host.docker.internal:6664"
    elif [[ -n "${TUNNEL_TARGET:-}" ]]; then
        log "NOTE: TUNNEL_TARGET is set — this recreates the shared 'tunnel' container."
    fi

    if "${proj[@]}" -f "$cf_compose" ps -q cloudflared 2>/dev/null | grep -q .; then
        log "Cloudflare tunnel already running — reusing it."
    else
        log "Starting the Cloudflare tunnel (first, before the stack)..."
        "${proj[@]}" -f "$cf_compose" up -d || die "Failed to start cloudflared"
    fi
    TUNNEL_ACTIVE=true

    # Named tunnel has a fixed hostname already in .env — nothing to discover.
    if [[ -n "${TUNNEL_ARGS:-}" ]]; then
        log "Named tunnel up — keeping EXT_PROXY_URL=${EXT_PROXY_URL:-<unset>}"
        return
    fi

    # A restarted container keeps its old logs, so scan only from this start.
    local cid started
    local -a since=(logs)
    cid=$("${proj[@]}" -f "$cf_compose" ps -q cloudflared 2>/dev/null | head -1 || true)
    started=$(docker inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null | cut -c1-19 || true)
    [[ -n "$started" ]] && since+=(--since "${started}Z")

    log "Reading the quick-tunnel URL..."
    local url="" i
    for ((i = 0; i < 30; i++)); do
        # `|| true` is load-bearing: grep exits 1 until the URL appears.
        url=$("${proj[@]}" -f "$cf_compose" "${since[@]}" cloudflared 2>/dev/null \
              | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1 || true)
        [[ -n "$url" ]] && break
        sleep 1
    done
    [[ -n "$url" ]] || die "cloudflared printed no *.trycloudflare.com URL within 30s.\n  Check: ${proj[*]} -f $cf_compose logs cloudflared"

    export EXT_PROXY_URL="$url"
    # post-build.sh and test.sh re-source .env, so the file is how the URL reaches
    # them; the per-chain source is updated too so use-chain.sh keeps it.
    write_kv "$PROJECT_DIR/.env" EXT_PROXY_URL "$url"
    [[ -n "${SOURCE_ENV_FILE:-}" && -f "${SOURCE_ENV_FILE:-}" ]] && write_kv "$SOURCE_ENV_FILE" EXT_PROXY_URL "$url"
    log "Tunnel URL: $url  (written to .env)"
}


# Simulated mode owns the tunnel and starts it first; live mode never touches it.
if [[ "$CHAIN" == "local" && "$USE_TUNNEL" != "true" ]]; then
    log "Local devnet — no tunnel; the proxy is reachable on localhost."
elif [[ "$SIMULATED_TEE" == "true" || "$USE_TUNNEL" == "true" ]]; then
    sync_tunnel
else
    log "Live mode — not starting the tunnel; EXT_PROXY_URL must already be reachable."
fi

if [[ "$USE_LOCAL" == "false" ]]; then
    # A plain container cannot attest, so MODE=0 here is a config error.
    [[ "$SIMULATED_TEE" == "true" ]] || die "SIMULATED_TEE=false with the local Docker stack: the container runs MODE=0 and cannot attest.
  For a local stack:   ./scripts/use-chain.sh $CHAIN --simulated
  For a devops TEE:    don't run start-services.sh — point EXT_PROXY_URL at their proxy and run post-build.sh"

    log "Starting services with Docker Compose..."

    # Dockerfile expects SOURCE_DATE_EPOCH for reproducible builds; unset, its
    # `touch -h -d @${SOURCE_DATE_EPOCH}` fails with "invalid date format '@'".
    if [[ -z "${SOURCE_DATE_EPOCH:-}" ]]; then
        if SOURCE_DATE_EPOCH=$(git -C "$PROJECT_DIR" log -1 --format=%ct 2>/dev/null) && [[ -n "$SOURCE_DATE_EPOCH" ]]; then
            export SOURCE_DATE_EPOCH
        else
            export SOURCE_DATE_EPOCH=0
        fi
    fi
    log "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH"

    # Build from the self-cloning proxy/Dockerfile; PROXY_VERSION comes from the chain table.
    if [[ -z "${REGISTRY:-}" ]]; then
        PROXY_IMAGE="local/tee-proxy:${PROXY_VERSION:-latest}"
        if ! docker image inspect "$PROXY_IMAGE" >/dev/null 2>&1; then
            PROXY_DOCKERFILE="$PROJECT_DIR/proxy/Dockerfile"
            [[ -f "$PROXY_DOCKERFILE" ]] || die "Image $PROXY_IMAGE not found and proxy Dockerfile missing at $PROXY_DOCKERFILE.
  Either set REGISTRY in .env to pull from a remote registry, or restore proxy/Dockerfile."
            BUILD_ARGS=(docker build -f "$PROXY_DOCKERFILE")
            [[ -n "${PROXY_VERSION:-}" ]] && BUILD_ARGS+=(--build-arg "TEE_PROXY_VERSION=$PROXY_VERSION")
            log "Building $PROXY_IMAGE from $PROXY_DOCKERFILE (self-cloning, no siblings)..."
            "${BUILD_ARGS[@]}" -t "$PROXY_IMAGE" "$PROJECT_DIR/proxy"                 || die "Failed to build tee-proxy image"
            log "$PROXY_IMAGE built successfully"
        else
            log "$PROXY_IMAGE already exists (use 'docker rmi $PROXY_IMAGE' to force rebuild)"
        fi
    fi

    COMPOSE_FILES=("-f" "$PROJECT_DIR/docker-compose.yaml")

    if [[ "$CHAIN" != "local" ]]; then
        OVERLAY="$PROJECT_DIR/docker-compose.$CHAIN.yaml"
        [[ -f "$OVERLAY" ]] || die "docker-compose.$CHAIN.yaml not found — run ./scripts/use-chain.sh $CHAIN to generate it"
        log "$CHAIN mode — attaching docker-compose.$CHAIN.yaml"
        COMPOSE_FILES+=("-f" "$OVERLAY")
    fi

    # Compose bind-mounts this as the proxy's config.toml; if missing, docker
    # makes a directory there and `up` dies with an opaque rootfs error.
    if [[ "$CHAIN" == "local" ]]; then
        PROXY_CFG="extension_proxy.docker.toml"
    else
        PROXY_CFG="extension_proxy.$CHAIN.docker.toml"
    fi
    if [[ -d "$PROJECT_DIR/config/proxy/$PROXY_CFG" ]]; then
        die "config/proxy/$PROXY_CFG is a directory — docker created it on an earlier run when the config was missing.
  rm -rf config/proxy/$PROXY_CFG && cp config/proxy/$PROXY_CFG.example config/proxy/$PROXY_CFG"
    elif [[ ! -f "$PROJECT_DIR/config/proxy/$PROXY_CFG" ]]; then
        die "config/proxy/$PROXY_CFG not found (it is gitignored — a fresh clone only has the .example).
  cp config/proxy/$PROXY_CFG.example config/proxy/$PROXY_CFG   # then fill in the [db] credentials"
    fi

    # --force-recreate is load-bearing: ext-proxy pins the node's teeId once at
    # startup (result.SetIdentity is set-once) and rejects results from a new one.
    docker compose "${COMPOSE_FILES[@]}" up -d --build --force-recreate || die "docker compose up failed"

    E2E="$SCRIPT_DIR/e2e.sh"
    EXT_PROXY_URL="${EXT_PROXY_URL:-http://localhost:6674}"
    log "Waiting for extension proxy at $EXT_PROXY_URL/info ..."
    "$E2E" wait-for-url "$EXT_PROXY_URL/info" 120

    log "Validating EXTENSION_ID against proxy..."
    PROXY_INFO=$(curl -sf "$EXT_PROXY_URL/info" 2>/dev/null || true)
    if [[ -n "$PROXY_INFO" ]]; then
        if ! echo "$PROXY_INFO" | grep -q "$EXTENSION_ID" 2>/dev/null; then
            echo -e "${RED}WARNING: EXTENSION_ID $EXTENSION_ID not found in proxy /info response${NC}" >&2
            echo -e "${RED}The proxy may be filtering for a different extension. Check config.${NC}" >&2
        fi
    fi

    echo ""
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN} Services started (Docker Compose)${NC}"
    echo -e "${GREEN}========================================${NC}"
    echo ""
    echo -e "${CYAN}Mode${NC}"
    if [[ "$CHAIN" == "local" ]]; then
        echo "  Local devnet"
    else
        echo "  $CHAIN (chain_id=$(chain_id_for "$CHAIN"))"
    fi
    echo ""
    echo -e "${CYAN}Services${NC}"
    echo "  redis, ext-proxy, extension-tee"
    [[ "$TUNNEL_ACTIVE" == "true" ]] && echo "  cloudflared (tunnel)"
    echo "  Proxy URL: $EXT_PROXY_URL"
    echo ""
    echo -e "${CYAN}Commands${NC}"
    echo "  Logs:    docker compose ${COMPOSE_FILES[*]} logs -f"
    echo "  Stop:    ./scripts/stop-services.sh --chain $CHAIN"
    # The tunnel survives stop-services.sh on purpose — killing it rotates the URL.
    [[ "$TUNNEL_ACTIVE" == "true" ]] &&         echo "  Stop tunnel too: ./scripts/stop-services.sh --chain $CHAIN --tunnel"
    exit 0
fi

# --- Local Go process mode (--local) ---
log "Starting services as local Go processes (--local)..."

E2E="$SCRIPT_DIR/e2e.sh"
PID_DIR="$PROJECT_DIR/out/pids"
LOG_DIR="$PROJECT_DIR/out/logs"

BIN_DIR="$PROJECT_DIR/out/bin"
mkdir -p "$BIN_DIR"
log "Building Go binaries..."
cd "$PROJECT_DIR/go/tools"
go build -o "$BIN_DIR/start-tee" ./cmd/start-tee
go build -o "$BIN_DIR/start-proxy" ./cmd/start-proxy

log "Starting extension TEE node..."
EXTENSION_ID="$EXTENSION_ID" "$E2E" start ext-tee "$PID_DIR/ext-tee.pid" "$LOG_DIR/ext-tee.log" \
    "$BIN_DIR/start-tee" -extensionID "$EXTENSION_ID"

log "Waiting for extension TEE to initialize..."
sleep 5

log "Starting Redis via Docker Compose..."
docker compose -f "$PROJECT_DIR/docker-compose.yaml" up -d redis
log "Waiting for Redis on :6382..."
retries=0
while ! docker compose -f "$PROJECT_DIR/docker-compose.yaml" exec -T redis redis-cli ping > /dev/null 2>&1; do
    retries=$((retries + 1))
    if [ $retries -ge 15 ]; then
        die "Redis container failed to become healthy"
    fi
    sleep 1
done
log "Redis on :6382 ready"

log "Starting extension proxy..."
PROXY_PRIVATE_KEY="$PROXY_PRIVATE_KEY" "$E2E" start ext-proxy "$PID_DIR/ext-proxy.pid" "$LOG_DIR/ext-proxy.log" \
    "$BIN_DIR/start-proxy"

cd "$PROJECT_DIR"

if [[ "${EXT_PROXY_URL:-}" != *"localhost"* && "${EXT_PROXY_URL:-}" != *"127.0.0.1"* && -n "${EXT_PROXY_URL:-}" ]]; then
    log "NOTE: EXT_PROXY_URL=$EXT_PROXY_URL (not localhost) — health check targets localhost:6664 anyway"
fi
log "Waiting for extension proxy..."
"$E2E" wait-for-url "http://localhost:6664/info" 60

EXT_TEE_PID=$(cat "$PID_DIR/ext-tee.pid" 2>/dev/null || echo "?")
EXT_PROXY_PID=$(cat "$PID_DIR/ext-proxy.pid" 2>/dev/null || echo "?")

echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN} Services started (local Go processes)${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo -e "${CYAN}Processes${NC}"
echo "  Extension Redis  Docker container (port 6382)"
echo "  Extension TEE    PID $EXT_TEE_PID"
echo "  Extension Proxy  PID $EXT_PROXY_PID"
echo "  Proxy URL        http://localhost:6664"
echo ""
echo -e "${CYAN}Logs${NC}"
echo "  Redis log        docker compose logs redis"
echo "  TEE log          $LOG_DIR/ext-tee.log"
echo "  Proxy log        $LOG_DIR/ext-proxy.log"
echo ""
echo -e "${CYAN}Commands${NC}"
echo "  Status:  $SCRIPT_DIR/e2e.sh status $PID_DIR"
echo "  Stop:    $SCRIPT_DIR/stop-services.sh --local"
