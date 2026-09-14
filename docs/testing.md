# Testing

Independent layers. Unit and check suites need no chain; the end-to-end run needs
a registered TEE.

| Layer | Command | Needs |
|---|---|---|
| Extension units, one language | `./scripts/test-unit.sh python` | nothing |
| Extension units, every language | `./scripts/test-unit.sh --all` | nothing |
| Deploy-tooling units | `cd go/tools && go test ./...` | nothing |
| Dependency pin consistency | `./scripts/check-versions.sh` | nothing |
| Script portability (macOS/bash 3.2) | `./scripts/check-portability.sh` | Docker for the bash 3.2 layer |
| Docs standard | `./scripts/check-docs.sh` | nothing |
| End-to-end round-trip | `bash ./scripts/test.sh` | running stack + registered TEE |

`test-unit.sh` reads each language's `LANGUAGE_SETUP_CMD` / `LANGUAGE_TEST_CMD`
from its `language.env`, so it has no per-language logic and a new language needs
no change to it. `--skip-setup` reuses installed deps; the `go` target also runs
`go/tools`, a separate module. Its venv/`python3` setup step is POSIX-only — on
Windows run the suites directly: `cd python && python -m unittest discover -s
tests -p 'test_*.py'`, `cd typescript && npm ci && npm test`.

## Extension units (Python / TypeScript)

The two implementations mirror each other file for file, so the suites cover the
same ground in both languages:

| Suite | Covers |
|---|---|
| `abi` | ABI encoding/decoding of the `(bytes message, bytes signature)` result |
| `base-crypto` | secp256k1 primitives — key derivation, signing |
| `crypto` | ECIES unseal of the encrypted key payload |
| `encoding` | instruction payload framing |
| `handlers` | the `UPDATE` and `SIGN` handlers end to end, in-process |

TypeScript runs on vitest (`typescript/src/__tests__/*.test.ts`); Python on
`unittest` (`python/tests/test_*.py`).

## Deploy-tooling units (`go/tools`)

| Package | Covers |
|---|---|
| `pkg/fccutils` | registration state machine, `TeeStatus` handling, revert decoding, FTDC policy-consistency check |
| `pkg/support` | chain client / contract binding wiring |
| `pkg/validate` | the pre-flight checks and report rendering behind `verify-deploy` |

`go test ./...` in `go/` (the extension module) reports **no test files** — the Go
extension is covered by the end-to-end run, not by unit tests.

## Pre-flight validation

Checks config and on-chain state without sending a transaction. Run it before
`post-build.sh` when something looks off:

```bash
cd go/tools
go run ./cmd/verify-deploy -a "$ADDRESSES_FILE" -c "$CHAIN_URL" \
    -config ../../config/$CHAIN/extension.env -step all
```

`-step` narrows to `deploy`, `register`, `services`, `tee-version`,
`tee-machine`, or `test`; `-checks D5,R2` narrows to individual check IDs. Only
`deploy`, `register` and `all` need a live chain.

## End-to-end (`scripts/test.sh` → `cmd/run-test`)

Six steps, and each one can fail loudly on its own:

1. `setExtensionId()` on the deployed `InstructionSender` (idempotent)
2. fetch the TEE public key from the extension proxy
3. ECIES-encrypt a fixed test private key under that public key
4. send `updateKey` on-chain, poll for the result
5. send `sign(testMessage)` on-chain, poll for the result
6. ABI-decode the result, `ecrecover` the signer, assert it is the test key's
   address

Step 6 is the real assertion — a green run means the key survived the enclave
round-trip and the signature verifies on-chain terms. Running it against a
deployed Coston2 TEE, and diagnosing a red one:
[testing-against-coston2.md](testing-against-coston2.md).

## Which language is under test

`test.sh` exercises whatever image the stack is running, selected by `LANGUAGE`
in `.env`. To cover all three, re-run per language:

```bash
for l in go python typescript; do
  bash ./scripts/use-chain.sh coston2 "$l" --simulated
  bash ./scripts/start-services.sh && bash ./scripts/test.sh
done
```

Each language change is a new image and therefore a new `codeHash`, so
`post-build.sh` has to run again before `test.sh` on a real TEE.
