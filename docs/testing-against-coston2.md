# Testing against a deployed Coston2 extension

Verifying a TEE that already runs on a Confidential Space VM. Nothing here
deploys or rebuilds; the only state-changing step is `test.sh`, which sends two
on-chain instructions.

## 0. Point your checkout at it

A fresh clone has no `config/<chain>/extension.env` and no contract bindings, and
**must not** run `pre-build.sh` — that mints a new extension and orphans the live
TEE. Reconstruct both instead: see *Deploying from a fresh clone* in
[deployment-steps.md](deployment-steps.md).

```bash
bash ./scripts/use-chain.sh coston2 go   # deployed template: SIMULATED_TEE=false
# EXT_PROXY_URL must already point at the devops proxy
```

## 1. Is the TEE the one you think it is

```bash
curl -s "$EXT_PROXY_URL/info" | jq '.machineData'
```

| Field | Must be |
|---|---|
| `codeHash` | a real measured hash — `0x194844cf…` means you are talking to a simulated TEE |
| `extensionId` | equal to `config/<chain>/extension.env` |
| `initialOwner` | your `INITIAL_OWNER` |

## 2. Is it actually reachable and elected

```bash
./scripts/check-tee-machines.sh          # LIVE / STALE / UNREACHABLE / UNKNOWN per machine
```

For the raw on-chain list without the liveness check:

```bash
cd go/tools
REG=$(jq -r '.[]|select(.name=="FlareTeeManager").address' "$ADDRESSES_FILE")
go run ./cmd/query-tee -rpc "$CHAIN_URL" -reg "$REG" -ext "$((EXTENSION_ID))"
```

`-ext` takes the **decimal** extension id (`$((EXTENSION_ID))` converts the
bytes32 hex) and `-reg` defaults to an address that is not this chain's
`FlareTeeManager` — pass both. With the wrong registry you get `(none)` or a
`getActiveTeeMachines ERROR`, which reads like an empty active set.

Exactly one active machine is the healthy case. **Two or more means every
instruction is a coin flip** — the extras are stale identities from earlier VM
relaunches and must be paused (see the memory-only-key trap in
[deployment-steps.md](deployment-steps.md)). An empty set means the machine was
never promoted, was banned, or its version was disabled.

## 3. Full state diagnosis

```bash
cd go/tools
go run ./cmd/check-tee-state \
    -a "../../config/coston2/deployed-addresses.json" \
    -c "$CHAIN_URL" -p "$EXT_PROXY_URL" -instructionSender "$INSTRUCTION_SENDER"
```

Read-only — no transactions. It compares four things that must all agree:

| Source | Value |
|---|---|
| proxy `/info` | the live `extensionId` and `teeId` |
| on-chain TEE record | the extension the machine registered against |
| `InstructionSender` storage slot 0 | the id bound by `setExtensionId()` |
| `getActiveTeeMachines` | who actually receives instructions |

It ends with a verdict line that maps to a fix. `TeeStatus` values are
`NONE(0), INITIALIZED(1), PRODUCTION(2), SUSPENDED(3), PAUSED(4), BANNED(5)`;
`toProduction` accepts only `INITIALIZED(1)` or `PAUSED(4)`.

## 4. Pre-flight without sending anything

```bash
cd go/tools
go run ./cmd/verify-deploy -a "$ADDRESSES_FILE" -c "$CHAIN_URL" \
    -config ../../config/$CHAIN/extension.env -step tee-machine
```

## 5. The round-trip

```bash
bash ./scripts/test.sh
```

Sends `updateKey` then `sign`, polls for both results, and recovers the signer
from the returned signature. Details of the six steps: [testing.md](testing.md).

## Symptom → cause

| Symptom | Cause | Fix |
|---|---|---|
| Passes sometimes, times out others | more than one active machine; the stale one is dead | pause the stale `teeId` |
| Always times out at `pollAction` | proxy can't read the indexer, or the on-chain machine URL is stale | check the proxy's `[db]` block; re-register to rewrite the URL |
| `MachineManager.TooMany()` (`0xd65ac61e`) | `InstructionSender` bound to a different extension id than the TEE | use the address `check-tee-state` prints for the TEE's id |
| `Verification.TeeNotFound` | `NORMAL_PROXY_URL` is the other chain's FTDC proxy | must be `tee-proxy-coston2-1.flare.rocks` for Coston2 |
| `code hashes do not match` | `SIMULATED_TEE=true` against a real TEE | deployed template sets `false` |
| `signature must be 65 bytes, got 0` | `CHAIN_ID` unset in the TEE, so `chainID=0` | fix the VM's launch env |
| `Extension ID already set.` | `setExtensionId()` ran earlier against another id | the contract is spent — redeploy |
| `undefined: sign.InstructionSender` | bindings missing in a fresh clone | `bash ./scripts/generate-bindings.sh` |
