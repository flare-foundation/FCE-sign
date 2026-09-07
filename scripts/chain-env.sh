# chain-env.sh — the single chain table; resolve_chain picks config/<chain>/ and,
# for non-local chains, forces CHAIN_URL/ADDRESSES_FILE. tee-proxy: proxy/Dockerfile.

CHAINS="local coston coston2 songbird flare"

valid_chain() { [[ " $CHAINS " == *" ${1:-} "* ]]; }

# Empty for local — its proxy config carries whatever the devnet was built with.
chain_id_for() {
    case "${1:-}" in
        coston) echo 16 ;; coston2) echo 114 ;; songbird) echo 19 ;; flare) echo 14 ;;
        *) return 1 ;;
    esac
}

chain_rpc_for() { echo "https://$1-api.flare.network/ext/C/rpc"; }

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
