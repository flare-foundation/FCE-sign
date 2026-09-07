#!/usr/bin/env bash
# use-chain.sh <chain> [language] [--simulated] — scaffold and activate one chain.
# Run --help for what it creates; config/<chain>/deployed-addresses.json is the one input it cannot invent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPT_NAME="$(basename "$0")"
source "$SCRIPT_DIR/chain-env.sh"   # chain table: CHAINS, valid_chain, chain_id_for

LANGUAGES="go python typescript"

log()  { echo "[use-chain] $*"; }
warn() { echo "[use-chain] WARN: $*" >&2; }
die()  { echo "[use-chain] ERROR: $*" >&2; exit 1; }

usage() {
    cat <<EOF
use-chain.sh — Scaffold and activate everything one chain needs.

Usage:
  $SCRIPT_NAME <chain> [language] [--simulated]
                                ${CHAINS// / | }
                                language: ${LANGUAGES// / | } (which Dockerfile runs in the TEE)
  $SCRIPT_NAME --list           List chains with a .env.<chain> file.
  $SCRIPT_NAME -v | --versions  Show the tee-node / tee-proxy versions in use vs latest upstream.
  $SCRIPT_NAME -h | --help      Show this help.

--simulated activates .env.local.<chain> instead: SIMULATED_TEE=true and a
locally-run ext-proxy, still against the real chain.

Creates any missing per-chain files (.env.<chain>, proxy toml, compose
override), then activates the chain. Existing files are never overwritten —
delete one to regenerate it.
EOF
}

# Value of KEY $2 in file $1 (comment/quote-stripped); empty if unset.
# The trailing `|| true` matters: a missing key would otherwise trip pipefail.
get_val() {
    grep -E "^$2=" "$1" 2>/dev/null | head -1 \
        | sed -E "s/^[^=]*=//; s/[[:space:]]+#.*$//; s/[[:space:]]+$//" \
        | tr -d '"' || true
}

list_chains() {
    local any=0 f name active
    active=$(get_val "$PROJECT_DIR/.env" CHAIN)
    for f in "$PROJECT_DIR"/.env.*; do
        [[ -f "$f" ]] || continue
        name="${f##*/.env.}"
        case "$name" in example|template|sample|backup*|local.*) continue ;; esac
        [[ -f "$PROJECT_DIR/.env.local.$name" ]] && sim=" [+ simulated]" || sim=""
        [[ "$name" == "$active" ]] && echo "  $name (active)$sim" || echo "  $name$sim"
        any=1
    done
    [[ $any -eq 1 ]] || echo "  (none yet — run: $SCRIPT_NAME <chain>)"
}

# Address of contract $2 in deployed-addresses.json $1.
addr_of() { jq -r --arg n "$2" '.[] | select(.name == $n) | .address' "$1"; }

# Module $2's version in go.mod $1; empty if absent.
gomod_ver() { grep -E "^\s*$2 v" "$1" 2>/dev/null | head -1 | awk '{print $2}' || true; }

# Default value of build ARG $2 in Dockerfile $1.
arg_ver() { grep -E "^ARG $2=" "$1" 2>/dev/null | head -1 | sed -E 's/.*=//' || true; }

# Latest tag on the upstream repo $1; empty when offline or git is unavailable.
latest_tag() {
    timeout 10 git ls-remote --tags --refs "https://github.com/flare-foundation/$1.git" 2>/dev/null \
        | sed 's|.*refs/tags/||' | sort -V | tail -1 || true
}

# up-to-date / behind / unknown, comparing $1 against upstream tag $2.
state() {
    [[ -n "$1" && -n "$2" ]] || { echo "(offline)"; return; }
    [[ "$1" == "$2" ]] && { echo "up to date"; return; }
    echo "BEHIND"
}

# Bumping either version changes the attested codeHash, so the TEE must be re-registered.
upgrade_hint() {
    local n="${1:-<tag>}" p="${2:-<tag>}"
    echo
    echo "  bump both together (shared TeeInfoResponse), then rebuild and re-register:"
    echo "    > go -C go       get github.com/flare-foundation/tee-node@$n && go -C go mod tidy"
    echo "    > go -C go/tools get github.com/flare-foundation/tee-node@$n github.com/flare-foundation/tee-proxy@$p && go -C go/tools mod tidy"
    echo "    set ARG TEE_NODE_VERSION=$n   in python/Dockerfile and typescript/Dockerfile"
    echo "    set ARG TEE_PROXY_VERSION=$p  in proxy/Dockerfile"
    echo "    > ./scripts/start-services.sh && ./scripts/post-build.sh"
}

# What we build with, and how far behind upstream that is.
show_versions() {
    local lang node proxy chain node_latest proxy_latest go_pin py_pin
    local fmt='  %-10s using %-42s latest %-8s %s\n'

    lang=$(get_val "$PROJECT_DIR/.env" LANGUAGE); lang="${lang:-go}"
    chain=$(get_val "$PROJECT_DIR/.env" CHAIN);   chain="${chain:-coston2}"
    go_pin=$(gomod_ver "$PROJECT_DIR/go/go.mod" github.com/flare-foundation/tee-node)
    py_pin=$(arg_ver "$PROJECT_DIR/python/Dockerfile" TEE_NODE_VERSION)
    [[ "$lang" == "go" ]] && node="$go_pin" || node=$(arg_ver "$PROJECT_DIR/$lang/Dockerfile" TEE_NODE_VERSION)

    proxy=$(get_val "$PROJECT_DIR/.env" PROXY_VERSION)
    [[ -n "$proxy" ]] || proxy=$(arg_ver "$PROJECT_DIR/proxy/Dockerfile" TEE_PROXY_VERSION)

    node_latest=$(latest_tag tee-node)
    proxy_latest=$(latest_tag tee-proxy)

    local sim mode
    sim=$(get_val "$PROJECT_DIR/.env" SIMULATED_TEE); sim="${sim:-true}"
    [[ "$sim" == "true" ]] && mode="simulated (MODE=1)" || mode="live (MODE=0, devops-hosted TEE)"
    printf '  %-10s %s · %s · %s
' active "$chain" "$mode" "$lang"

    printf "$fmt" tee-node  "${node:-<unset>}"     "${node_latest:-?}"  "$(state "$node" "$node_latest")"
    printf "$fmt" tee-proxy "${proxy:-<unpinned>}" "${proxy_latest:-?}" "$(state "$proxy" "$proxy_latest")"

    if [[ "$(state "$node" "$node_latest")" == "BEHIND" || "$(state "$proxy" "$proxy_latest")" == "BEHIND" ]]; then
        upgrade_hint "$node_latest" "$proxy_latest"
    fi

    # The Go image and the Python/TS images clone different tee-node refs when these disagree.
    [[ "$lang" == "go" || -z "$py_pin" || "$py_pin" == "$go_pin" ]] \
        || warn "go.mod pins $go_pin but python/typescript clone $py_pin — the images differ"
}

# --- Argument parsing ---
[[ $# -ge 1 ]] || { usage; exit 1; }
case "$1" in
    -h|--help) usage; exit 0 ;;
    --list)    log "available chains:"; list_chains; exit 0 ;;
    -v|--versions) log "versions:"; show_versions; exit 0 ;;
esac

CHAIN=""; LANGUAGE_ARG=""; SIMULATED=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --simulated) SIMULATED=true; shift ;;
        -*) die "unknown flag: $1 (try --help)" ;;
        *)
            if [[ -z "$CHAIN" ]]; then CHAIN="$1"
            elif [[ -z "$LANGUAGE_ARG" ]]; then LANGUAGE_ARG="$1"
            else die "unexpected argument: $1 (try --help)"; fi
            shift ;;
    esac
done

valid_chain "$CHAIN" || die "unknown chain '$CHAIN' (expected ${CHAINS// /, })"
if [[ -n "$LANGUAGE_ARG" ]]; then
    [[ " $LANGUAGES " == *" $LANGUAGE_ARG "* ]] \
        || die "unknown language '$LANGUAGE_ARG' (expected ${LANGUAGES// /, })"
fi
IS_LOCAL=false; [[ "$CHAIN" == "local" ]] && IS_LOCAL=true
CHAIN_ID=""

ADDR_JSON="$PROJECT_DIR/config/$CHAIN/deployed-addresses.json"
ENV_FILE="$PROJECT_DIR/.env.$CHAIN"
SIM_ENV_FILE="$PROJECT_DIR/.env.local.$CHAIN"
ACTIVE_ENV="$PROJECT_DIR/.env"
TOML_DOCKER="$PROJECT_DIR/config/proxy/extension_proxy.$CHAIN.docker.toml"
COMPOSE="$PROJECT_DIR/docker-compose.$CHAIN.yaml"

command -v jq >/dev/null || die "jq is required"

# --- 0. The one non-generatable input (local devnet deploys its own) ---
if [[ "$IS_LOCAL" == "false" ]]; then
    CHAIN_ID="$(chain_id_for "$CHAIN")"
    RPC="$(chain_rpc_for "$CHAIN")"
    [[ -f "$ADDR_JSON" ]] || die "config/$CHAIN/deployed-addresses.json is missing.
This is the per-network Flare deployment dump (FlareTeeManager, FlareSystemsManager, ...)
and cannot be generated here. Copy it from the tee deployment / e2e repo for '$CHAIN',
then re-run: $SCRIPT_NAME $CHAIN"

    FSM=$(addr_of "$ADDR_JSON" FlareSystemsManager)
    RELAY=$(addr_of "$ADDR_JSON" Relay)
    VOTER_REG=$(addr_of "$ADDR_JSON" VoterRegistry)
    for v in FSM RELAY VOTER_REG; do
        [[ "${!v}" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "$v not found in $ADDR_JSON"
    done
fi

# A file with no trailing newline would glue an appended key onto its last line.
ensure_nl() { [[ -s "$1" && -n "$(tail -c1 "$1")" ]] && printf '\n' >> "$1"; return 0; }

# Replace KEY $1 line with KEY=$2 in file $3 (append if absent).
set_kv() {
    local file="${3:-$ENV_FILE}"
    if grep -qE "^$1=" "$file"; then
        sed -i "s|^$1=.*|$1=$2|" "$file"
    else
        ensure_nl "$file"
        printf '%s=%s\n' "$1" "$2" >> "$file"
    fi
}

# --- 1. .env.<chain> ---
# Cloned from the active .env line for line; only chain-specific values are rewritten.
if [[ -f "$ENV_FILE" ]]; then
    log "keep    .env.$CHAIN (exists)"
    # Files predating per-chain pinning have no PROXY_VERSION; never overwrite a set one.
else
    donor=""
    if [[ -f "$ACTIVE_ENV" ]]; then
        donor="$ACTIVE_ENV"
    elif [[ -f "$PROJECT_DIR/.env.example" ]]; then
        donor="$PROJECT_DIR/.env.example"
    else
        die "no .env or .env.example to clone .env.$CHAIN from"
    fi
    donor_chain=$(get_val "$donor" CHAIN)
    cp "$donor" "$ENV_FILE"
    set_kv CHAIN "$CHAIN"
    set_kv SIMULATED_TEE false
    if [[ "$IS_LOCAL" == "true" ]]; then
        set_kv LOCAL_MODE true
        set_kv SIMULATED_TEE true
        set_kv CHAIN_URL "http://127.0.0.1:8545"
        # Empty, not a testnet path: pre-build then auto-detects the sim_dump.
        set_kv ADDRESSES_FILE ""
    else
        set_kv LOCAL_MODE false
        set_kv CHAIN_URL "$RPC"
        set_kv ADDRESSES_FILE "./config/$CHAIN/deployed-addresses.json"
        set_kv NORMAL_PROXY_URL "https://tee-proxy-$CHAIN-1.flare.rocks"
    fi
    # Never guessed and never carried over — the donor chain's proxy URL is wrong here.
    set_kv EXT_PROXY_URL ""
    warn "EXT_PROXY_URL left empty in .env.$CHAIN — set it from devops (or your tunnel)"
    log "created .env.$CHAIN (cloned from ${donor##*/}${donor_chain:+ [$donor_chain]}, chain values rewritten)"
fi

# --- 1b. .env.local.<chain> — the simulated variant, cloned from the real one ---
if [[ "$SIMULATED" == "true" && "$IS_LOCAL" == "false" ]]; then
    if [[ -f "$SIM_ENV_FILE" ]]; then
        log "keep    .env.local.$CHAIN (exists)"
    else
        cp "$ENV_FILE" "$SIM_ENV_FILE"
        set_kv SIMULATED_TEE true "$SIM_ENV_FILE"
        set_kv EXT_PROXY_URL "" "$SIM_ENV_FILE"
        warn "EXT_PROXY_URL left empty in .env.local.$CHAIN — set it to your tunnel URL (docs/cloudflared.md)"
        log "created .env.local.$CHAIN (simulated TEE, local ext-proxy)"
    fi
    set_kv SIMULATED_TEE true "$SIM_ENV_FILE"
    SOURCE_ENV="$SIM_ENV_FILE"
else
    # The flag decides the mode; without it the chain is live.
    [[ "$IS_LOCAL" == "true" ]] || set_kv SIMULATED_TEE false "$ENV_FILE"
    SOURCE_ENV="$ENV_FILE"
fi

[[ -n "$LANGUAGE_ARG" ]] && { set_kv LANGUAGE "$LANGUAGE_ARG" "$SOURCE_ENV"; log "language: $LANGUAGE_ARG"; }

# --- 2. Proxy toml (Docker) — from the committed example, addresses from the dump ---
if [[ "$IS_LOCAL" == "true" ]]; then
    :   # local uses the committed extension_proxy.docker.toml
elif [[ -f "$TOML_DOCKER" ]]; then
    log "keep    ${TOML_DOCKER#"$PROJECT_DIR"/} (exists)"
else
    TOML_TEMPLATE="$PROJECT_DIR/config/proxy/extension_proxy.coston2.docker.toml.example"
    [[ -f "$TOML_TEMPLATE" ]] || die "${TOML_TEMPLATE#"$PROJECT_DIR"/} missing — nothing to template the proxy config from"

    # Value of toml key $2 in file $1 (quotes/comments stripped); empty if unset.
    toml_val() {
        grep -E "^$2[[:space:]]*=" "$1" 2>/dev/null | head -1 \
            | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+#.*$//' | tr -d '"' || true
    }

    # Indexer creds are usually shared, so carry [db] from another chain and report it.
    DB_DONOR=""
    for d in coston2 coston songbird flare; do
        [[ "$d" == "$CHAIN" ]] && continue
        f="$PROJECT_DIR/config/proxy/extension_proxy.$d.docker.toml"
        [[ -f "$f" ]] || continue
        h=$(toml_val "$f" host)
        [[ -n "$h" && "$h" != \<* ]] || continue
        DB_DONOR="$d"
        break
    done

    sed -e "1s|.*|# Docker-specific $CHAIN proxy config — generated by use-chain.sh (delete to regenerate).|" \
        -e "s|^chain_id[[:space:]]*=.*|chain_id = $CHAIN_ID|" \
        -e "s|^flare_systems_manager[[:space:]]*=.*|flare_systems_manager = \"$FSM\"|" \
        -e "s|^relay[[:space:]]*=.*|relay = \"$RELAY\"|" \
        -e "s|^voter_registry[[:space:]]*=.*|voter_registry = \"$VOTER_REG\"|" \
        "$TOML_TEMPLATE" > "$TOML_DOCKER"

    if [[ -n "$DB_DONOR" ]]; then
        f="$PROJECT_DIR/config/proxy/extension_proxy.$DB_DONOR.docker.toml"
        sed -i \
            -e "s|^host[[:space:]]*=.*|host = \"$(toml_val "$f" host)\"|" \
            -e "s|^port[[:space:]]*=.*|port = $(toml_val "$f" port)|" \
            -e "s|^database[[:space:]]*=.*|database = \"$(toml_val "$f" database)\"|" \
            -e "s|^username[[:space:]]*=.*|username = \"$(toml_val "$f" username)\"|" \
            -e "s|^password[[:space:]]*=.*|password = \"$(toml_val "$f" password)\"|" \
            "$TOML_DOCKER"
    fi
    log "created ${TOML_DOCKER#"$PROJECT_DIR"/}${DB_DONOR:+ ([db] carried from $DB_DONOR — verify)}"
fi

# --- 3. Compose override — from the coston2 one, values swapped ---
if [[ "$IS_LOCAL" == "true" ]]; then
    :   # local runs docker-compose.yaml with no override
elif [[ -f "$COMPOSE" ]]; then
    log "keep    docker-compose.$CHAIN.yaml (exists)"
else
    TEMPLATE="$PROJECT_DIR/docker-compose.coston2.yaml"
    [[ -f "$TEMPLATE" ]] || die "docker-compose.coston2.yaml missing — nothing to template the compose override from"
    sed -e "s/coston2/$CHAIN/g" -e "s/Coston2/${CHAIN^}/g" \
        -e "s/CHAIN_ID:-114/CHAIN_ID:-$CHAIN_ID/" "$TEMPLATE" > "$COMPOSE"
    log "created docker-compose.$CHAIN.yaml"
fi

# --- 4. Activate ---
# .env is a disposable copy — back up hand-edits before they are silently discarded.
if [[ -f "$ACTIVE_ENV" ]]; then
    # Back up unless this exact content is already saved as some .env.<chain> —
    # keying off CHAIN= would miss a hand-written .env whose chain file is absent.
    saved=false
    for f in "$PROJECT_DIR"/.env.*; do
        [[ -f "$f" && "$f" != *.backup ]] || continue
        diff -q "$ACTIVE_ENV" "$f" >/dev/null 2>&1 && { saved=true; break; }
    done
    if [[ "$saved" == "false" ]]; then
        cp "$ACTIVE_ENV" "$PROJECT_DIR/.env.backup"
        warn ".env had edits not saved in any .env.<chain> — copied to .env.backup (edit .env.<chain> files, not .env)"
    fi
fi
cp "$SOURCE_ENV" "$ACTIVE_ENV" || die "failed to copy $SOURCE_ENV to .env"
# Older hand-written env files may predate the CHAIN= convention.
if ! grep -qE '^CHAIN=' "$ACTIVE_ENV"; then
    ensure_nl "$ACTIVE_ENV"
    printf 'CHAIN=%s\n' "$CHAIN" >> "$ACTIVE_ENV"
    warn "${SOURCE_ENV##*/} has no CHAIN= line — appended CHAIN=$CHAIN to .env (add it there too)"
fi
log "active chain: $CHAIN${CHAIN_ID:+ (chain_id=$CHAIN_ID)}  [${SOURCE_ENV##*/}]"

# --- 5. Summary + what still needs a human ---
key_val=$(get_val "$ACTIVE_ENV" DEPLOYMENT_PRIVATE_KEY)
log "  CHAIN_URL              = $(v=$(get_val "$ACTIVE_ENV" CHAIN_URL);        echo "${v:-<unset>}")"
log "  EXT_PROXY_URL          = $(v=$(get_val "$ACTIVE_ENV" EXT_PROXY_URL);    echo "${v:-<unset>}")"
log "  NORMAL_PROXY_URL       = $(v=$(get_val "$ACTIVE_ENV" NORMAL_PROXY_URL); echo "${v:-<unset>}")"
log "  PROXY_VERSION          = $(v=$(get_val "$ACTIVE_ENV" PROXY_VERSION);    echo "${v:-<unpinned>}")"
log "  SIMULATED_TEE          = $(v=$(get_val "$ACTIVE_ENV" SIMULATED_TEE);    echo "${v:-<unset>}")"
log "  LANGUAGE               = $(v=$(get_val "$ACTIVE_ENV" LANGUAGE);         echo "${v:-go}")"
log "  INITIAL_OWNER          = $(v=$(get_val "$ACTIVE_ENV" INITIAL_OWNER);    echo "${v:-<unset>}")"
log "  DEPLOYMENT_PRIVATE_KEY = $([[ -n "$key_val" ]] && echo "<set>" || echo "<unset>")"

# Deployment artifacts are already per chain — flag only that this chain has none.
EXT_ENV="$PROJECT_DIR/config/$CHAIN/extension.env"
if [[ -f "$EXT_ENV" ]]; then
    log "  EXTENSION_ID           = $(v=$(get_val "$EXT_ENV" EXTENSION_ID); echo "${v:-<unset>}")"
else
    warn "no config/$CHAIN/extension.env yet — run ./scripts/pre-build.sh $CHAIN before starting services"
fi

todo=0
for f in "$SOURCE_ENV" "$TOML_DOCKER"; do
    [[ -f "$f" ]] || continue
    if grep -qiE '^[^#]*=[^#]*<[a-z][a-z0-9_-]+>' "$f" 2>/dev/null; then
        [[ $todo -eq 0 ]] && warn "placeholders remain — fill these in before deploying:"
        todo=1
        grep -niE '^[^#]*=[^#]*<[a-z][a-z0-9_-]+>' "$f" | sed "s|^|[use-chain]   ${f#"$PROJECT_DIR"/}:|"
    fi
done
exit 0
