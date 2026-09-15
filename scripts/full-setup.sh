#!/usr/bin/env bash
# full-setup.sh — Run the complete extension lifecycle: pre-build → start → post-build → test.
#
# Usage:
#   ./scripts/full-setup.sh                          # setup only, docker compose, local devnet
#   ./scripts/full-setup.sh --test                   # setup + run e2e test
#   ./scripts/full-setup.sh --local                  # start services as Go processes instead of docker
#   ./scripts/full-setup.sh --chain coston           # target Coston testnet (chain_id=16)
#   ./scripts/full-setup.sh --chain coston2 --test   # target Coston2 testnet + run tests
#
# Flags:
#   --chain <name>   local | coston | coston2 | songbird | flare (default: local)
#   --local          run TEE + proxy as background Go processes instead of Docker
#   --test           run scripts/test.sh after setup
#   --tunnel         also start the shared cloudflared tunnel (project "tunnel")
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/chain-env.sh"   # chain table: CHAINS, valid_chain, chain_rpc_for

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[full-setup]${NC} $*"; }
warn() { echo -e "${YELLOW}[full-setup]${NC} $*"; }
die()  { echo -e "${RED}[full-setup] ERROR:${NC} $*" >&2; exit 1; }

RUN_TESTS=false
USE_TUNNEL=false
USE_LOCAL=false
CHAIN_ARG=""
# Prints this script's own header block, so --help can never drift from it.
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --test) RUN_TESTS=true; shift ;;
        --tunnel) USE_TUNNEL=true; shift ;;
        --local) USE_LOCAL=true; shift ;;
        --chain) [[ $# -ge 2 ]] || die "--chain requires a value (${CHAINS// /|})"
                 CHAIN_ARG="$2"; shift 2 ;;
        --chain=*) CHAIN_ARG="${1#--chain=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

# Validate before anything with a side effect — the .env copy below is one.
[[ -z "$CHAIN_ARG" ]] || valid_chain "$CHAIN_ARG" || die "Unknown --chain value: $CHAIN_ARG (valid: ${CHAINS// /, })"

# --chain must activate its env BEFORE .env is loaded, or the flag switches the
# chain while every other value still belongs to the previously active one.
if [[ -n "$CHAIN_ARG" && -f "$PROJECT_DIR/.env.$CHAIN_ARG" ]]; then
    cp "$PROJECT_DIR/.env.$CHAIN_ARG" "$PROJECT_DIR/.env"
    log "Activated .env.$CHAIN_ARG → .env"
elif [[ -n "$CHAIN_ARG" && "$CHAIN_ARG" != "local" ]]; then
    warn "No .env.$CHAIN_ARG found — using the existing .env as-is, which may target a different chain."
    warn "Run ./scripts/use-chain.sh $CHAIN_ARG to generate it (env, proxy toml, compose override)."
fi

# --- Resolve chain (flag > env > legacy LOCAL_MODE) ---
if [[ -f "$PROJECT_DIR/.env" ]]; then
    set -a
    source "$PROJECT_DIR/.env"
    set +a
fi

# Chain precedence: an explicit --chain wins; otherwise CHAIN from .env (set by
# use-chain.sh); otherwise the legacy LOCAL_MODE default.
CHAIN="${CHAIN_ARG:-${CHAIN:-}}"
[[ -n "$CHAIN" ]] || { resolve_chain_default; }

valid_chain "$CHAIN" || die "Unknown --chain value: $CHAIN (valid: ${CHAINS// /, })"
if [[ "$CHAIN" == "local" ]]; then
    export LOCAL_MODE="true"
else
    export LOCAL_MODE="false"
    export ADDRESSES_FILE="${ADDRESSES_FILE:-$PROJECT_DIR/config/$CHAIN/deployed-addresses.json}"
    export CHAIN_URL="${CHAIN_URL:-$(chain_rpc_for "$CHAIN")}"
    export NORMAL_PROXY_URL="${NORMAL_PROXY_URL:-https://tee-proxy-$CHAIN-1.flare.rocks}"
    export CHAIN_ID="${CHAIN_ID:-$(chain_id_for "$CHAIN")}"
fi
export CHAIN

log "Chain: $CHAIN"

if [[ "$CHAIN" == "coston" ]]; then
    if ! (echo > /dev/tcp/127.0.0.1/3306) >/dev/null 2>&1; then
        warn "No service on 127.0.0.1:3306 — the ext-proxy needs a Coston indexer DB."
        warn "Point the proxy at a reachable Coston indexer — see docs/deployment-steps.md."
    fi
fi

# --- Phase 1: Pre-build ---
echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
echo -e "${CYAN}║  Phase 1: Pre-build                  ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
"$SCRIPT_DIR/pre-build.sh" "$CHAIN" || die "Pre-build failed"

# --- Phase 1.5: Extension setup ---
if [[ -x "$SCRIPT_DIR/extension-setup.sh" ]]; then
    echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  Phase 1.5: Extension setup          ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
    "$SCRIPT_DIR/extension-setup.sh" "$CHAIN" || die "Extension setup failed"
fi

# --- Phase 2: Start services ---
echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
echo -e "${CYAN}║  Phase 2: Start services             ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
START_ARGS=(--chain "$CHAIN")
[[ "$USE_LOCAL" == "true" ]] && START_ARGS+=(--local)
[[ "$USE_TUNNEL" == "true" ]] && START_ARGS+=(--tunnel)
"$SCRIPT_DIR/start-services.sh" "${START_ARGS[@]}" || die "Failed to start services"

# --- Phase 3: Post-build ---
echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
echo -e "${CYAN}║  Phase 3: Post-build                 ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
"$SCRIPT_DIR/post-build.sh" "$CHAIN" || die "Post-build failed"

# --- Phase 3.5: Extension post-setup ---
if [[ -x "$SCRIPT_DIR/extension-post-setup.sh" ]]; then
    echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  Phase 3.5: Extension post-setup     ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
    "$SCRIPT_DIR/extension-post-setup.sh" "$CHAIN" || die "Extension post-setup failed"
fi

# --- Phase 4: Test (optional) ---
if [[ "$RUN_TESTS" == "true" ]]; then
    echo -e "\n${CYAN}╔══════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  Phase 4: Test                       ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
    "$SCRIPT_DIR/test.sh" "$CHAIN" || die "Tests failed"
fi

echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN} Full setup complete${NC}"
if [[ "$RUN_TESTS" == "true" ]]; then
    echo -e "${GREEN} (including tests)${NC}"
fi
echo -e "${GREEN}========================================${NC}"
echo ""
STOP_HINT="./scripts/stop-services.sh --chain $CHAIN"
[[ "$USE_LOCAL" == "true" ]] && STOP_HINT="$STOP_HINT --local"
echo -e "${CYAN}Stop services:${NC}  $STOP_HINT"
