# Getting started

Run the whole extension on your machine — TEE and proxy as local Docker
containers with a **simulated** TEE, talking to the real Coston2 chain through a
public tunnel. No GCP VM, no devops hand-off.

For a real Confidential Space deploy, see [deployment-steps.md](deployment-steps.md).

## Prerequisites

| Tool                              | Why                                        | Check                                          |
| --------------------------------- | ------------------------------------------ | ---------------------------------------------- |
| Docker Desktop (Linux containers) | builds + runs the stack                    | `docker info`                                  |
| Go 1.25.1+                        | runs `go/tools/` on your machine           | `go version`                                   |
| Foundry + `jq` + `curl`           | Solidity build, bindings, JSON             | `forge --version`                              |
| Bash                              | the scripts (Git Bash on Windows)          | `bash --version`                               |
| —                                 | the tunnel runs in Docker, started for you | [cloudflared.md](cloudflared.md)               |
| Indexer DB access                 | the proxy reads TEE events from it         | ask a Flare team member                        |
| Funded key on Coston2             | every deploy tx                            | [faucet](https://faucet.flare.network/coston2) |

No sibling repos. `tee-node` and `tee-proxy` are fetched from GitHub at build
time (Go modules pinned in `go.sum`; the proxy image `git clone`s tee-proxy).

## 1. Activate a chain and a language

```bash
bash ./scripts/use-chain.sh coston2 go --simulated   # or: python | typescript
bash ./scripts/use-chain.sh --list                   # chains that have a .env
bash ./scripts/use-chain.sh --status                 # active chain, mode, language, files
bash ./scripts/use-chain.sh --versions               # versions in use vs latest upstream
```

One command readies a chain end to end. It creates anything missing — never
overwriting — then copies the chosen env file over `.env`:

| File                                               | Holds                                                                      |
| -------------------------------------------------- | -------------------------------------------------------------------------- |
| `.env.<chain>`                                     | the chain's env, cloned from the active one with chain values rewritten    |
| `.env.local.<chain>`                               | the `--simulated` variant of the same                                      |
| `config/proxy/extension_proxy.<chain>.docker.toml` | proxy config; addresses from the dump, `[db]` carried from a sibling chain |
| `docker-compose.<chain>.yaml`                      | compose override, templated off the Coston2 one                            |

The one thing it cannot invent is `config/<chain>/deployed-addresses.json` — the
per-network Flare deployment dump. It must exist before you activate a chain.

Every other script then takes the chain as an optional first argument and falls
back to `CHAIN=` in `.env`, so `./scripts/pre-build.sh coston` and
`./scripts/pre-build.sh` (with coston active) are the same run. The chain table
itself — the valid names, chain ids and RPC URLs — lives in one file,
[`scripts/chain-env.sh`](../scripts/chain-env.sh); adding a network means adding a
line there and dropping in its addresses dump.

Chain and TEE are independent axes — `local` picks the **chain**, `--simulated`
picks the **TEE**:

|                 | `local`                          | `<chain> --simulated`       | `<chain>` (live)        |
| --------------- | -------------------------------- | --------------------------- | ----------------------- |
| chain           | Hardhat on localhost, id `31337` | real, e.g. Coston2 id `114` | same                    |
| gas             | free and fake                    | real faucet funds           | real faucet funds       |
| TEE             | simulated                        | simulated                   | real Confidential Space |
| `SIMULATED_TEE` | `true`                           | `true`                      | `false`                 |
| `LOCAL_MODE`    | `true`                           | `false`                     | `false`                 |
| tunnel          | none — proxy on localhost        | required (local Docker)     | devops-hosted           |

`local` forces `SIMULATED_TEE=true`: you cannot attest real hardware against a
devnet. `use-chain.sh local` writes a correct `.env.local`, but deploying on it
needs a Hardhat devnet and its addresses dump, neither of which ships here.

`MODE` is not in `.env` at all — `start-services.sh` derives it from
`SIMULATED_TEE` (`true`→`1`, `false`→`0`) and exports it, so the container and
the tooling cannot disagree.

Deployment artifacts are per chain — `config/<chain>/extension.env`,
`deploy.log`, `register-tee.state` — so switching chains never disturbs them.
`.env` itself is a disposable copy: edit `.env.<chain>`, not `.env`, or
`use-chain.sh` will back your edits up to `.env.backup` and overwrite them.

## 2. Fill in `.env` and the proxy config

Set `DEPLOYMENT_PRIVATE_KEY` (no `0x`) and `INITIAL_OWNER` in
`.env.local.coston2`, then create the proxy's indexer credentials — gitignored,
chain-specific, and load-bearing: without them the proxy never sees instruction
responses and `test.sh` times out.

```bash
cp config/proxy/extension_proxy.coston2.docker.toml.example \
   config/proxy/extension_proxy.coston2.docker.toml
# fill the [db] block: host, port, database, username, password
```

## 3. The tunnel is automatic

`start-services.sh` starts the Cloudflare tunnel before any other container when
`SIMULATED_TEE=true` — or on request with `--tunnel`, and never on
`CHAIN=local` — reads its URL and writes `EXT_PROXY_URL` into `.env` and
`.env.local.<chain>`. A tunnel that is already running is reused, not restarted.
`stop-services.sh` stops it last. `full-setup.sh --tunnel` and
`start-services.sh --tunnel` force it up in live mode. Otherwise nothing to do by
hand — details and the stable-hostname option: [cloudflared.md](cloudflared.md).

## 4. Run it

```bash
bash ./scripts/full-setup.sh --chain coston2 --test
```

Or one phase at a time:

```bash
./scripts/pre-build.sh        # deploy InstructionSender + register extension → config/<chain>/extension.env
./scripts/start-services.sh   # redis + ext-proxy + extension-tee
./scripts/post-build.sh       # whitelist codeHash + register the TEE machine
./scripts/test.sh             # on-chain UPDATE then SIGN, verify the recovered signer
./scripts/stop-services.sh    # tear down
```

`pre-build.sh` writes `EXTENSION_ID` and `INSTRUCTION_SENDER` to
`config/<chain>/extension.env`; every later script reads it automatically.

## 5. Confirm the TEE is what you think it is

```bash
curl -s "$EXT_PROXY_URL/info" | jq '.machineData'
```

| Field          | Expected (simulated)                                          |
| -------------- | ------------------------------------------------------------- |
| `codeHash`     | `0x194844cf…` — the simulated hash; production **rejects** it |
| `extensionId`  | matches `config/<chain>/extension.env`                        |
| `initialOwner` | matches your `INITIAL_OWNER`                                  |

## Symptom → cause

| Symptom                                        | Cause                                                                | Fix                                                                                  |
| ---------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| `test.sh` polls forever, `/action/result` 404s | proxy can't reach the indexer, or the on-chain machine URL is stale  | check the `[db]` block; re-register or repoint the machine                           |
| `connect: connection refused` from ext-proxy   | indexer host/creds wrong or unreachable                              | fix `extension_proxy.<chain>.docker.toml`                                            |
| `Verification.TeeNotFound`                     | `NORMAL_PROXY_URL` points at the other chain's FTDC proxy            | match it to `CHAIN`                                                                  |
| `Verification.ChallengeExpired`                | attestation challenge went stale                                     | re-run `post-build.sh` (it passes `-command rRap`)                                   |
| `start-services.sh` refuses to start           | `SIMULATED_TEE=false` with the local Docker stack                    | activate `--simulated`, or don't run the local stack for a devops TEE                |
| `MachineManager.TooMany()`                     | `INSTRUCTION_SENDER` and the registered TEE disagree on extension id | run `check-tee-state` — see [testing-against-coston2.md](testing-against-coston2.md) |
| `undefined: sign.InstructionSender`            | contract bindings not generated                                      | `bash ./scripts/generate-bindings.sh`                                                |
| `pre-build.sh` refuses to run                  | `config/<chain>/extension.env` exists                                | intended; `--force` mints a new extension and orphans the old TEE                    |
