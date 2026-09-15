#!/usr/bin/env bash
#
# Stop extension services.
#
# By default, stops Docker Compose services, picking the compose overlay from
# --chain (or env CHAIN, or legacy LOCAL_MODE).
#
# Pass --local to stop background Go processes instead.
#
# --tunnel also stops the shared tunnel; without it the tunnel is left up, because
# other extensions reuse that container and stopping it rotates their URL too.
#
# Usage:
#   ./scripts/stop-services.sh                       # local devnet, docker compose
#   ./scripts/stop-services.sh --chain coston        # Coston, docker compose
#   ./scripts/stop-services.sh --local               # background Go processes
#   ./scripts/stop-services.sh --chain coston2 --tunnel   # also stop the tunnel
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/chain-env.sh"   # chain table: CHAINS, valid_chain

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
log()  { echo -e "${GREEN}[stop-services]${NC} $*"; }
die()  { echo -e "${RED}[stop-services] ERROR:${NC} $*" >&2; exit 1; }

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

# Chain precedence: an explicit --chain wins; otherwise use CHAIN from .env
# (set by use-chain.sh); otherwise fall back to the LOCAL_MODE default below.
CHAIN="${CHAIN_ARG:-${CHAIN:-}}"

LOCAL_MODE="${LOCAL_MODE:-true}"

[[ -n "$CHAIN" ]] || { resolve_chain_default; }
valid_chain "$CHAIN" || die "Unknown --chain value: $CHAIN (valid: ${CHAINS// /, })"

if [[ "$USE_LOCAL" == "true" ]]; then
    E2E="$SCRIPT_DIR/e2e.sh"
    PID_DIR="$PROJECT_DIR/out/pids"

    log "Stopping background Go processes..."
    "$E2E" stop-all "$PID_DIR"
    log "Done."
else
    COMPOSE_FILES=("-f" "$PROJECT_DIR/docker-compose.yaml")
    [[ "$CHAIN" != "local" && -f "$PROJECT_DIR/docker-compose.$CHAIN.yaml" ]] && COMPOSE_FILES+=("-f" "$PROJECT_DIR/docker-compose.$CHAIN.yaml")

    # Irrelevant on `down`, but compose warns when it is unset.
    export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

    log "Stopping Docker Compose services (chain: $CHAIN)..."
    docker compose "${COMPOSE_FILES[@]}" down
    log "Done."
fi

# Stopped last: simulated runs own the tunnel. Other extensions reuse this
# container, so tearing it down rotates their URL too.
CF_COMPOSE="$PROJECT_DIR/docker-compose.cloudflared.yaml"
if [[ -f "$CF_COMPOSE" ]]; then
    CF_PROJ=(docker compose)
    [[ "$USE_LOCAL" == "true" ]] && CF_PROJ+=(-p tunnel-local)
    if [[ "$USE_TUNNEL" == "true" || "${SIMULATED_TEE:-true}" == "true" ]]; then
        if "${CF_PROJ[@]}" -f "$CF_COMPOSE" ps -q cloudflared 2>/dev/null | grep -q .; then
            log "Stopping the Cloudflare tunnel (last)..."
            "${CF_PROJ[@]}" -f "$CF_COMPOSE" down || log "WARNING: failed to stop cloudflared"
        fi
    elif "${CF_PROJ[@]}" -f "$CF_COMPOSE" ps -q cloudflared 2>/dev/null | grep -q .; then
        log "Leaving the Cloudflare tunnel running (pass --tunnel to stop it)."
    fi
fi
