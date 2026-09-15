# Architecture

The sign extension stores one secp256k1 private key inside a TEE and signs
arbitrary messages with it. The key never leaves the enclave; it arrives
ECIES-encrypted under the TEE's own public key and lives in memory only.

> Demonstration repo. Delivering a secret through on-chain calldata is public
> and permanent — a production extension delivers secrets off-chain.

## Instruction flow

```
User EOA
  │ updateKey(encryptedKey) / sign(message)   [payable]
  ▼
InstructionSender (contracts/InstructionSender.sol)
  │ getRandomTeeIds(extensionId, 1) → sendInstructions(...)
  ▼
FlareTeeManager diamond  ── emits TeeInstructionsSent
  ▼
ext-proxy (tee-proxy)  ── reads the event from the Flare indexer DB
  ▼
TEE node (tee-node)    ── POST /action to the extension server
  ▼
extension server (go/ | python/ | typescript/)
  │ UPDATE → decrypt + store key      SIGN → sign message with stored key
  ▼
result → proxy → chain → /action/result
```

## On-chain API

| Constant / function | Value |
|---|---|
| `OP_TYPE_KEY` | `bytes32("KEY")` |
| `OP_COMMAND_UPDATE` | `bytes32("UPDATE")` |
| `OP_COMMAND_SIGN` | `bytes32("SIGN")` |
| `updateKey(bytes)` | encrypted key payload → TEE decrypts and stores |
| `sign(bytes)` | raw message → TEE returns `(bytes message, bytes signature)` |
| `setExtensionId()` | one-shot; scans the registry for this contract's id |

`setExtensionId()` reverts once `_extensionId != 0` and has no reset — see the
one-shot binding trap in [deployment-steps.md](deployment-steps.md).

## Three interchangeable implementations

`LANGUAGE` in `.env` picks which one runs in the TEE. A directory is an
implementation iff it holds a `language.env` manifest — the scripts glob
`*/language.env`, so adding a fourth language means adding that file plus a
conforming Dockerfile, and no script changes.

| Language | Source | Dockerfile | Reproducibility |
|---|---|---|---|
| Go (default) | [`go/`](../go/) | [`go/Dockerfile`](../go/Dockerfile) | bit-for-bit, cross-machine |
| Python | [`python/`](../python/) | [`python/Dockerfile`](../python/Dockerfile) | same-machine only |
| TypeScript | [`typescript/`](../typescript/) | [`typescript/Dockerfile`](../typescript/Dockerfile) | same-machine only |

All three expose the same HTTP surface and answer the same `(opType, opCommand)`
pairs. Cross-machine gaps and their consequence for attestation:
[reproducibility.md](reproducibility.md).

## Go layout

| Path | Role |
|---|---|
| `go/cmd/docker/main.go` | entry point baked into the image |
| `go/internal/config/config.go` | op-type / op-command constants, env |
| `go/internal/extension/extension.go` | UPDATE and SIGN handlers |
| `go/pkg/server/server.go` | HTTP server the TEE node calls |
| `go/pkg/types/types.go` | request/result payload types |
| `go/tools/` | deploy + registration CLIs — run on your machine, never in the TEE |

## Tooling (`go/tools/cmd/`)

| Command | Does |
|---|---|
| `deploy-contract` | deploys `InstructionSender` |
| `register-extension` | registers the extension, mints `EXTENSION_ID` |
| `set-governance` | writes the governance signer set + threshold on-chain |
| `allow-tee-version` | whitelists a `codeHash` for the extension |
| `register-tee` | pre-register → attest → availability check → to-production |
| `run-test` | end-to-end UPDATE + SIGN round-trip with signature recovery |
| `check-tee-state` | read-only diagnosis of proxy vs on-chain state |
| `query-tee` | lists active TEE machines for an extension id |
| `check-tee-machines.sh` | labels each registered machine LIVE / STALE / UNREACHABLE / UNKNOWN |
| `update-tee-url.sh` | repoints a registered machine at a new proxy URL, no re-attestation |
| `test-unit.sh` | runs each language's own suite via its `language.env` |
| `verify-deploy` / `audit-deploy` | pre-flight and post-mortem checks |

## Runtime services

| Service | Host port | Container port |
|---|---|---|
| redis | 6382 | 6379 |
| ext-proxy (internal) | 6673 | 6663 |
| ext-proxy (external) | 6674 | 6664 |
| extension-tee | — | 5501 config, 7701 sign, 7702 extension |
