# chain-env.sh — the single chain table; resolve_chain picks config/<chain>/ and,
# for non-local chains, forces CHAIN_URL/ADDRESSES_FILE. tee-proxy: proxy/Dockerfile.

CHAINS="local coston coston2 songbird flare"

valid_chain() { [[ " $CHAINS " == *" ${1:-} "* ]]; }

chain_id_for() {
    case "${1:-}" in
        local) echo 31337 ;;
        coston) echo 16 ;; coston2) echo 114 ;; songbird) echo 19 ;; flare) echo 14 ;;
        *) return 1 ;;
    esac
}

chain_rpc_for() { echo "https://$1-api.flare.network/ext/C/rpc"; }

# This chain's extension.env. No flat fallback: config/extension.env belongs to
# whichever chain wrote it last, and would hand one chain's id to another.
extension_env_path() { echo "$PROJECT_DIR/config/${1:-$CHAIN}/extension.env"; }

resolve_chain() {
    CHAIN_ARG="${1:-${CHAIN:-}}"
    if [[ -z "$CHAIN_ARG" ]]; then
        echo "usage: $(basename "$0") <${CHAINS// /|}>" >&2
        exit 1
    fi
    valid_chain "$CHAIN_ARG" || {
        echo "unknown chain '$CHAIN_ARG' (expected ${CHAINS// /, })" >&2
        exit 1
    }
    # local: CHAIN_URL/.env defaults and sim_dump auto-detect stay in charge.
    if [[ "$CHAIN_ARG" != "local" ]]; then
        CHAIN_URL="$(chain_rpc_for "$CHAIN_ARG")"
        ADDRESSES_FILE="$PROJECT_DIR/config/$CHAIN_ARG/deployed-addresses.json"
    fi
    CHAIN="$CHAIN_ARG"
    CHAIN_CONFIG_DIR="$PROJECT_DIR/config/$CHAIN_ARG"
    mkdir -p "$CHAIN_CONFIG_DIR"
    # Go tools read the per-chain dir through this.
    export EXTENSION_CONFIG_DIR="$CHAIN_CONFIG_DIR"
}

# Resolve CHAIN as every script here does: explicit wins, then legacy LOCAL_MODE.
resolve_chain_default() {
    local want="${1:-${CHAIN:-}}"
    if [[ -z "$want" ]]; then
        [[ "${LOCAL_MODE:-true}" == "true" ]] && want="local" || want="coston2"
    fi
    resolve_chain "$want"
}
