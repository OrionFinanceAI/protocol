# Formal verification (Halmos)

Bounded symbolic execution of the core contracts with [Halmos](https://github.com/a16z/halmos). Hardhat stays the
primary toolchain; this directory adds a Foundry-compatible build next to it. Tracking issue: #295 (spike: #297).

> Status: the property catalogue (#296) is in place; **no property beyond two trivial access-control rules has a proof yet**.
> The `check_` tests here are the feasibility spike (#297 onwards turns catalogue rows into proofs).

## Layout

| Path                    | Purpose                                                                     |
| ----------------------- | --------------------------------------------------------------------------- |
| `foundry.toml` (root)   | Mirrors `hardhat.config.ts`: solc 0.8.34, optimizer 10 runs, viaIR, cancun  |
| `halmos.toml` (root)    | Halmos defaults (`check_` prefix, loop bound 3, build dir `formal/out`)     |
| `formal/test/`          | Halmos tests (`*.halmos.t.sol`) and the shared harness `FormalBase.sol`     |
| `formal/properties.yml` | Property catalogue, source of truth (`protocol/<AREA>-<NN>`, public IDs and `external:` only) |
| `formal/PROPERTIES.md`  | Generated readable table of the catalogue (do not edit)                     |
| `formal/scripts/properties.py` | `check` validates the catalogue, `render` regenerates `PROPERTIES.md`  |
| `formal/requirements.txt` | Pinned halmos (0.3.3) and its dependencies; forge pin (1.5.1) in comments |

Ignored: `formal/out`, `formal/cache`, `formal/.venv`. Hardhat does not see `formal/` (it compiles `contracts/` and runs
`test/`); verified with `pnpm test` (528 passing) after adding these files.

## Run

```bash
foundryup --install v1.5.1                      # forge pin
uv venv --python 3.12 formal/.venv              # NOT python 3.15 (pre-release, ensurepip fails)
uv pip install --python formal/.venv/bin/python -r formal/requirements.txt
formal/.venv/bin/halmos                          # from the repo root; builds, then runs every check_*
```

Remappings are two lines (`@openzeppelin/contracts{,-upgradeable}` -> `node_modules/...`), kept in `foundry.toml`.
They resolve through the pnpm symlinks, so they follow whatever `pnpm install` produced.

## Gotchas

- **Do not run a bare `forge build` before `halmos`.** Halmos needs AST and storage-layout output
  (`forge build --ast --extra-output storageLayout metadata`). A plain build fills `formal/out` without ASTs and Halmos then
  skips every contract (`KeyError: 'ast'`) because the cache looks fresh. Fix: `rm -rf formal/out formal/cache`.
- `halmos.toml` sets `forge-build-out = "formal/out"`; Halmos otherwise looks in `./out`.
- Halmos loads `.env` through python-dotenv and prints warnings if it contains unparseable lines. Harmless.
- No forge-std: the two cheatcode interfaces (`svm`, `hevm`) are declared in `FormalBase.sol`, so there is no git submodule
  or new npm dependency.

## Harness: what the LiquidityOrchestrator needs

`FormalBase._deployProtocol()` mirrors `test/helpers/deployUpgradeable.ts`:

- Every upgradeable contract (`OrionConfig`, `PriceAdapterRegistry`, `LiquidityOrchestrator`, `TransparentVaultFactory`)
  has a constructor calling `_disableInitializers()`. The harness must deploy the implementation and then an
  `ERC1967Proxy(impl, abi.encodeCall(initialize, ...))`; initialising the implementation reverts. Tests talk to the proxy.
- Vaults are `BeaconProxy` instances created via `TransparentVaultFactory.createVault` (caller must be a whitelisted
  manager; the owner is one by default). Beacon: `UpgradeableBeacon(vaultImpl, owner)`.
- Wiring order matters: registry and LO into config first (one-shot setters, `AlreadyRegistered` on repeat), then
  `setVaultFactory`, `setMaxOrionVaults` (default cap is 0), then `addWhitelistedAsset` (needs the registry and LO set,
  and calls `validatePriceAdapter` / `validateExecutionAdapter` on the adapters).
- The SP1 verifier is stored but not called until a proof-checking phase, so the skeleton uses a dummy non-zero address.
  Proof-phase properties will need a symbolic/mock verifier (an `external:` assumption).
- Result: 1 config, 1 LO, 2 transparent vaults, 2 whitelisted assets (6-decimal underlying and an 18-decimal asset B with
  mock adapters). Encrypted vaults are not deployed yet.
- All of it is deployed in `setUp()`, which Halmos executes concretely.

## Report

Machine: Apple Silicon Mac, forge 1.5.1, halmos 0.3.3 (z3 4.12.6 / yices 2.6.4), solc 0.8.34 (viaIR).

| Measure                                                                    | Result                                      |
| -------------------------------------------------------------------------- | ------------------------------------------- |
| `forge build` (clean, all 105 files incl. `contracts/test` and sp1)        | ~37 s                                       |
| Halmos cold run (its own `forge build --ast ...` + tests)                  | ~41-44 s build, then ~1-2 s of checking      |
| Halmos incremental (only `formal/test` changed)                            | ~11 s build                                 |
| All 6 `check_` tests                                                       | ~1.5 s, 1 path each, no solver timeouts     |
| `setUp` for the 2-vault / 2-asset harness                                  | ~0.5 s                                      |
| `setUp` with 10 vaults / 18 vaults (concrete, linear, ~0.2 s per vault)    | ~1.9 s / ~4.3 s                              |

What was exercised and worked:

- **delegatecall**: all calls go through ERC1967 and Beacon proxies (symbolic caller into the proxy, impl code via
  delegatecall). No problem.
- **keccak / mapping slots**: ERC-20 balances and allowances, `pendingDeposit` queues, EnumerableSet/Map, with a symbolic
  investor and a symbolic amount (`check_probe_requestDeposit`).
- **Loops and external calls**: `_handleStart` (vault-set snapshot), one commitment minibatch, `createVault` ->
  `addOrionVault`, ERC-20 `safeTransferFrom` into the LO.
- **Time**: `hevm.warp` with a symbolic timestamp, then `performUpkeep` from Idle into `StateCommitment`.

Nothing hit an "unsupported" path in this spike. Not yet exercised, so these remain risks for #297 onward:

- Proof phases (`_verifyPerformData`): decoding of symbolic `bytes` (`publicValues`, `statesBytes`) and the SP1 verifier call.
  Expect a symbolic mock verifier and bounded-length `bytes`.
- Sell/buy legs with hostile adapters (reentrancy through `IExecutionAdapter` / `IPriceAdapter`).
- Hashing symbolic-length dynamic data (state commitment over many vaults/assets), and loops whose bound is symbolic.
- Multi-step sequences: every extra call in a sequence multiplies the paths, and with a vault set of N each phase loops N times.

Recommended bounds (to be confirmed once the first real LO property runs): **2 vaults x 2 assets** as the default
(underlying + one more asset), 3 x 3 for properties about ordering / cursors / skipped entries, `--loop 3` (the
`halmos.toml` default), minibatch size 1 so partial batches are reachable with few calls. Setup cost is not the limiter (it is
linear and small); path explosion in symbolic multi-call sequences is, and that was not measured here. Each spec must record
the bound in `properties.yml` (`bounds:`).

## Tests in this spike

- `Smoke.halmos.t.sol`: harness shape check; `check_CFG_01_*` access control on `OrionConfig.setMaxFulfillBatchSize` with
  a symbolic non-owner caller, plus a control showing the owner succeeds (so the rule is not vacuous).
- `Probe.halmos.t.sol`: `check_LO_01_*` (`pause` access control) and two probes (symbolic `requestDeposit`; symbolic-time
  `performUpkeep` start and first commitment minibatch). The probes are feasibility evidence, not catalogue entries.

## Property catalogue

`formal/properties.yml` lists what must always be true, one row per property, with the method (`halmos`, `fuzz`,
`structural`), the `bounds` it is checked at, its assumptions (public IDs or `external:` names only) and its status.
Method policy: control flow, access control, state machine and accounting conservation go to Halmos; anything through
`Math.mulDiv` with symbolic operands goes to fuzz/differential tests. Workflow when adding or changing a row:

```bash
formal/.venv/bin/python -I formal/scripts/properties.py check     # schema, ID and assumption references, test names
formal/.venv/bin/python -I formal/scripts/properties.py render    # refresh formal/PROPERTIES.md
```

Status vocabulary: `todo` (statement incomplete or blocked on a spec decision), `specified` (precise, no proof yet),
`proven` (within the recorded bounds), `violated`, `out-of-scope`. `existing_tests` is a repo-local extension to the
cross-repo schema that lists the Hardhat tests already exercising a property.
