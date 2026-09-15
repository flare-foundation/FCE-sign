# Deployment steps

Deploy the sign extension to Coston or Coston2 on a real GCP Confidential Space
VM, then operate it. For the local simulated stack, see
[getting-started.md](getting-started.md).

| Mode | TEE | Proxy | `SIMULATED_TEE` / `MODE` |
|---|---|---|---|
| Confidential Space VM | real attestation | devops-hosted | `false` / `0` |
| Local + tunnel | simulated | your Docker stack | `true` / `1` |

## Platform traps — read these before you deploy

They are properties of FCC, not of this extension. Each one is silent and
presents as something else.

### The TEE key exists only in memory

Confidential Space has no persistent storage, so **every relaunch mints a new
`teeId`**. The previous machine stays **active** on-chain with a key nobody
holds, and `getRandomTeeIds` load-balances across active machines — so roughly
half your instructions route to a dead node and never complete (`/action/result`
404s, the poll times out).

```bash
./scripts/check-tee-machines.sh          # LIVE / STALE / UNREACHABLE / UNKNOWN per machine
./scripts/check-tee-machines.sh --pause  # confirm each stale machine, then pause it
./scripts/check-tee-machines.sh --pause --include-unreachable   # also offer the unanswered
```

`check-tee-machines.sh` asks each registered machine's own proxy which key it
holds and compares it to the registered `teeId`. **`UNREACHABLE` is not `LIVE`** —
a proxy that never answers cannot be compared, so the script reports no stale
machines even when every one of them is dead. `--include-unreachable` offers those
too, one prompt each; it needs `DEPLOYMENT_PRIVATE_KEY` and never touches FTDC
(`extensionId=0`) machines.

`UNKNOWN` means the machine registered with no URL at all — nothing to ask, and
nothing will ever reach it.

There is no `unpause` — recovery is `toProduction` with a fresh availability
proof. **Never pause the live machine.** The live `teeId` is
`keccak256(pubkey.x ‖ pubkey.y)[12:]` from the proxy's `/info`; `check-tee-state`
prints it alongside `getActiveTeeMachines` for every extension involved.

### `setExtensionId()` is one-shot

`InstructionSender.setExtensionId()` requires `_extensionId == 0` and has no
reset. Bound to the wrong id, every `updateKey` / `sign` reverts on
`getRandomTeeIds` and the contract must be redeployed. `run-test` calls it
idempotently as its first step, so **register the extension before anything
touches the contract**, and never point a fresh `pre-build.sh --force` run at an
InstructionSender that is already bound.

### The launch policy aborts the workload

Confidential Space rejects any env var outside the image's
`tee.launch_policy.allow_env_override` label and exits `exit_code=4` *before* the
workload starts. This image allows exactly:

```
LOG_LEVEL, PROXY_URL, INITIAL_OWNER, EXTENSION_ID, CHAIN_URL, MODE,
CONFIG_PORT, SIGN_PORT, EXTENSION_PORT
```

Diff the launcher's `Image Labels` against its `Envs:` before blaming the code.
The label is baked in, so widening it means a new image → new `codeHash` →
re-register.

> `GOVERNANCE_SIGNERS` and `GOVERNANCE_THRESHOLD` are **not** in that list.
> `docker-compose.yaml` passes them locally, but a Confidential Space VM cannot,
> so the node uses its built-in default while `set-governance` writes yours —
> `register-tee` then reverts with `InvalidGovernanceHash`. Keep the on-chain set
> equal to what the deployed node actually derives, or add both vars to the label
> and rebuild.

### Deploy by digest, not tag

Attestation pins the `codeHash` registered on-chain. A tag can be re-pushed; a
rebuild changes the hash. Mirror between registries by digest and never rebuild
on the target infra:

```bash
crane copy <src>/sign-extension@sha256:<digest> <dst>/sign-extension:v0.1.0
```

Python and TypeScript images are only *same-machine* reproducible — see
[reproducibility.md](reproducibility.md). Build the release image once, on one
machine, and hand it off by registry pull.

### `SIMULATED_TEE=false` on real hardware, and set `CHAIN_ID`

FTDC rejects simulated TEEs, so a VM needs `SIMULATED_TEE=false`. Locally the two
cannot drift: `start-services.sh` derives `MODE` from `SIMULATED_TEE` and refuses
to start the Docker stack with `SIMULATED_TEE=false`, which a plain container
cannot attest. An unset `CHAIN_ID` leaves `chainID=0` and every signature comes
back empty (`signature must be 65 bytes, got 0`).

## Prerequisites

Everything in [getting-started.md](getting-started.md), plus a GCP Confidential
Space VM (or a devops contact to hand the image to) and public HTTPS routed to
port `6664` of the proxy container.

## 1. Deployer key

```bash
cast wallet new
cast wallet address --private-key 0x<private-key>
```

The derived address becomes `INITIAL_OWNER`. Fund it:
[Coston](https://faucet.flare.network/coston) ·
[Coston2](https://faucet.flare.network/coston2).

## 2. `.env.<chain>`

```bash
cp .env.example .env.coston2        # or .env.coston
```

The values that matter for a deployed run:

```bash
CHAIN=coston2
CHAIN_URL=https://coston2-api.flare.network/ext/C/rpc    # derived, see below
ADDRESSES_FILE=./config/coston2/deployed-addresses.json  # derived, see below
NORMAL_PROXY_URL=https://tee-proxy-coston2-1.flare.rocks
EXT_PROXY_URL=                       # empty until step 6
LOCAL_MODE=false
SIMULATED_TEE=false
DEPLOYMENT_PRIVATE_KEY=<no 0x prefix>
INITIAL_OWNER=0x<address from step 1>
LANGUAGE=go                          # go | python | typescript
```

```bash
bash ./scripts/use-chain.sh coston2 go
```

Edit the chain template, never `.env` directly — `use-chain.sh` overwrites it.

`CHAIN_URL` and `ADDRESSES_FILE` are **derived from `CHAIN`**, not settings:
`resolve_chain` in [`scripts/chain-env.sh`](../scripts/chain-env.sh) overwrites
both for any non-local chain, so editing them in `.env` changes nothing for
`pre-build.sh` / `post-build.sh` / `test.sh`. To point a chain at a different RPC,
change `chain_rpc_for()`.

| Variable | Coston | Coston2 |
|---|---|---|
| `CHAIN_URL` | `…coston-api…` | `…coston2-api…` |
| `ADDRESSES_FILE` | `config/coston/…` | `config/coston2/…` |
| `NORMAL_PROXY_URL` | `tee-proxy-coston-1.flare.rocks` | `tee-proxy-coston2-1.flare.rocks` |
| proxy `chain_id` | `16` | `114` |

`PROXY_VERSION` picks the tee-proxy tag: `.env` if set, else `proxy/Dockerfile`'s
`ARG TEE_PROXY_VERSION`. It is the image tag **and** the build arg, so one pin
covers every chain. `./scripts/use-chain.sh -v` prints what tee-node and tee-proxy
resolve to and how that compares to the latest upstream tag.

Other overrides worth knowing: `TEE_VERSION` (default `v0.1.0`; re-using a
version string for a different `codeHash` reverts with `VersionAlreadyExists`),
`EXT_PROXY_HOST_URL` (when the host-internal URL differs from the public one),
`WAIT_TIMEOUT`, `EXTENSION_OWNER_KEY`.

## 3. Indexer DB credentials

The proxy queries a Flare indexer DB for TEE events and instruction responses.
Config lives in `config/proxy/extension_proxy.<chain>.docker.toml` — gitignored,
chain-specific, **never cross the creds between chains**.

```bash
cp config/proxy/extension_proxy.coston2.docker.toml.example \
   config/proxy/extension_proxy.coston2.docker.toml
```

```toml
[db]
host = "<indexer-host>"
port = 3306
database = "indexer"
username = "<user>"
password = "<pass>"
```

For Coston, copy the Coston2 file, set `chain_id = 16`, and swap the
`[addresses]` block (`flare_systems_manager`, `relay`, `voter_registry`) for the
Coston values.

## 4. Register the extension

```bash
bash ./scripts/pre-build.sh
cat config/$CHAIN/extension.env            # EXTENSION_ID + INSTRUCTION_SENDER
```

Each run mints a **new** extension and overwrites `config/<chain>/extension.env`, so the
script refuses to run if that file exists. `--force` opts in — and orphans any
TEE already registered against the old id (`test.sh` then reverts with
`MachineManager.TooMany()`).

## 5. Build the image

```bash
bash ./scripts/build-image.sh                 # .env's LANGUAGE, tag v0.1.0
bash ./scripts/build-image.sh -l typescript -v v0.1.1
```

It pins `SOURCE_DATE_EPOCH` to the commit timestamp, verifies `MODE=0` is baked
in, and writes `sign-extension-<language>-<version>.tar`. Confirm before shipping:

```bash
docker inspect <image> --format '{{range .Config.Env}}{{println .}}{{end}}' | grep MODE
docker inspect <image> --format '{{index .RepoDigests 0}}'
```

## 6. Deploy on the VM

Hand off:

| Item | Value |
|---|---|
| Image | registry URL **pinned by digest**, or the tar |
| Launch env | `INITIAL_OWNER`, `CHAIN_URL`, `EXTENSION_ID`, `PROXY_URL` |
| Networking | public HTTPS → proxy container port `6664` |
| Proxy | needs its own indexer DB credentials (step 3) |

Every launch env var must appear in `allow_env_override` — see the trap above.
You get back the public proxy URL; put it in `.env.<chain>` as `EXT_PROXY_URL`
and re-run `use-chain.sh`.

## 7. Verify `/info`

```bash
curl -s "$EXT_PROXY_URL/info" | jq '.machineData'
```

| Field | Expected |
|---|---|
| `platform` | starts `0x4743505f414d445f534556…` (GCP_AMD_SEV) |
| `codeHash` | real measured hash — **not** `0x194844cf…` (simulated) |
| `extensionId` | matches `config/<chain>/extension.env` |
| `initialOwner` | matches your `INITIAL_OWNER` |

A wrong `extensionId` is a container restart with a corrected env override — no
rebuild.

## 8. Register the TEE machine

```bash
bash ./scripts/post-build.sh
```

Runs `allow-tee-version` → `set-governance` → `register-tee -command rRap`.

| Letter | Step |
|---|---|
| `r` | pre-register |
| `R` | `RequestTeeAttestation` — issues a fresh challenge |
| `a` | FTDC availability check |
| `p` | to-production |

`R` is load-bearing: plain `r` skips itself once the machine is registered, so
re-runs would revert with `Verification.ChallengeExpired`. Don't drop it.

## 9. End-to-end test

```bash
bash ./scripts/test.sh
```

Deeper checks and diagnosis: [testing-against-coston2.md](testing-against-coston2.md).

## Re-deploying

| Change | Do |
|---|---|
| Extension image | rebuild → new `codeHash` → `post-build.sh` → `test.sh` |
| VM relaunch | new `teeId`: pause the stale machine, then `post-build.sh` |
| Proxy URL rotated | `./scripts/update-tee-url.sh` — one tx, no attestation; re-registering a long-running TEE trips `ChallengeExpired` |
| `FlareTeeManager` diamond redeployed | `pre-build.sh --force` → send the new `EXTENSION_ID` to the VM operator → re-curl `/info` → `post-build.sh` → `test.sh` |

## Deploying from a fresh clone without re-minting

`pre-build.sh` both generates bindings and mints a new extension — running it
against a live TEE orphans it. Reconstruct the two gitignored artifacts instead:

```bash
bash ./scripts/generate-bindings.sh   # forge build + abigen only, no chain writes

EXTENSION_ID=$(curl -s "$EXT_PROXY_URL/info" | jq -r '.machineData.extensionId')
CHAIN= cast call <FlareTeeManager> \
    "getTeeExtensionInstructionsSender(uint256)(address)" "$EXTENSION_ID" \
    --rpc-url "$CHAIN_URL"
```

Write both values into `config/<chain>/extension.env` as `EXTENSION_ID=` and
`INSTRUCTION_SENDER=`, then run `post-build.sh` (idempotent) and `test.sh`.

The `CHAIN=` prefix stops `cast` from reading `.env`'s `CHAIN=coston2` as a chain
alias. A zero address back means no sender is registered for that id — run
`check-tee-state` before going further.

## Troubleshooting

Run the read-only diagnostic before changing anything:

```bash
cd go/tools && go run ./cmd/check-tee-state \
    -a "../../config/$CHAIN/deployed-addresses.json" \
    -c "$CHAIN_URL" -p "$EXT_PROXY_URL" -instructionSender "$INSTRUCTION_SENDER"
```

| Symptom | Verdict / cause | Fix |
|---|---|---|
| `test.sh` reverts `0xd65ac61e` (`TooMany()`) | `MISMATCH: InstructionSender ext=X ≠ TEE on-chain ext=Y` | point `INSTRUCTION_SENDER` at the address printed under `[TEE record ext=Y]` |
| `post-build.sh` reverts `InvalidTeeStatus()` | `status=2 (PRODUCTION)` | already promoted — skip `p`; `registration.go` short-circuits |
| `register-tee` reverts `InvalidGovernanceHash` | node's governance set ≠ on-chain set | align `GOVERNANCE_SIGNERS` / `GOVERNANCE_THRESHOLD` with the node's |
| Active set empty, all ids agree | machine banned or version disabled | `pause()` → re-promote (owner only) |
| Instructions complete ~half the time | a stale machine is still active | pause it |
| `exit_code=4`, no workload logs | env var outside `allow_env_override` | drop it or rebuild with a wider label |
