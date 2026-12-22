# Formal verification (Halmos)

Bounded symbolic execution of the core contracts with [Halmos](https://github.com/a16z/halmos). Hardhat stays the
primary toolchain; this directory adds a Foundry-compatible build next to it. Tracking issue: #295 (spike: #297).

> Status: the property catalogue (#296) is in place and the LiquidityOrchestrator phase machine is proven within
> bounds (#297, see [Proofs](#proofs-liquidityorchestrator-phase-machine)). The liveness gap it found
> (protocol/LO-23, #311) is fixed and proven. Everything else in the catalogue is still `specified`.

## Layout

| Path                    | Purpose                                                                     |
| ----------------------- | --------------------------------------------------------------------------- |
| `foundry.toml` (root)   | Mirrors `hardhat.config.ts`: solc 0.8.34, optimizer 10 runs, viaIR, cancun  |
| `halmos.toml` (root)    | Halmos defaults (`check_` prefix, loop bound 3, build dir `formal/out`)     |
| `formal/test/`          | Halmos tests (`*.halmos.t.sol`) and the harnesses `FormalBase.sol`, `LoBase.sol` |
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

## Proofs: LiquidityOrchestrator phase machine

`formal/test/LoPhaseMachine.halmos.t.sol` (harness: `LoBase.sol`). Phases: 0 Idle, 1 StateCommitment, 2 SellingLeg,
3 BuyingLeg, 4 ProcessVaultOperations. Run one proof: `formal/.venv/bin/halmos --contract LoPhaseMachineHalmosTest --function check_LO_04`.

How the proofs are built:

- Every proof starts from a state reached through **real calls** (`_driveTo`, `_toSellingLeg`, ...), never from a forged storage
  value, so no unreachable state can produce a false counterexample. Only the interesting inputs are symbolic: caller, time,
  minibatch sizes (1..2), leg shape (0..2 entries from underlying / B / C, amount 0 or not), slippage tolerance (0..10000,
  changed in any phase, #309), adapter outcome (revert or any reported amount), and arbitrary calldata
  (`svm.createCalldata`).
- The SP1 verifier is an always-accepting `MockSP1Verifier` (`external:sp1-verifier-sound`). Payloads are built the way the
  guest does: input commitment = stored commitment, output commitment = keccak of the encoded states.
- Asset C sits behind `FormalExecutionAdapter`, a hostile adapter: it can revert, report any amount, and call back into the
  protocol with arbitrary calldata. Asset B uses the honest mock adapter.
- Multi-call proofs model the guest after a failure: the re-proved legs drop the failed tokens and keep the executed prefix
  (`external:sp1-guest-skips-failed-tokens`, `external:sp1-guest-leg-order-stable`).

| Row | Test | Result |
| --- | ---- | ------ |
| LO-01 | `Probe.halmos.t.sol::check_LO_01_pause_onlyAdminOrGuardian` | proven |
| LO-02 | `check_LO_02_unpause_onlyOwner` | proven |
| LO-03 | `check_LO_03_ownerOnlyEntrypoints`, `check_LO_03_zeroAndRangeRejected` | proven |
| LO-04 | `check_LO_04_performUpkeep_gating` (+ control) | proven |
| LO-05 | `check_LO_05_callbackGating` | specified: no decommissioned vault in the harness |
| LO-06 | `check_LO_06_pairsAlongEpoch`, `check_LO_06_legMidState`, plus the leg and window proofs | proven |
| LO-07 | `check_LO_07_phaseWrittenOnlyByPerformUpkeep` (symbolic calldata, every phase, `upgradeToAndCall` excluded: UPG-02) | proven |
| LO-08 | `check_LO_08_idleStartsIffDue` | specified: the empty-registry clause is not covered |
| LO-09 | `check_LO_09_adminSettersFrozenWhenNotIdle` (+ control) | proven |
| LO-10 | `check_LO_10_epochCounterStep` (+ the assertion in the LO-07 proof) | proven |
| LO-12 | `check_LO_12_legStep` | proven under `sp1-guest-leg-order-stable` |
| LO-13 | `check_LO_13_vaultOperationsWindows` | proven (empty queues) |
| LO-14 | `check_LO_14_failureIsolation` | specified: epoch delta and events of the reverted frame are not observable here |
| LO-15 | `check_LO_15_approvalsCleared` | proven |
| LO-16 | `check_LO_16_reentrantAdapter` (adapter calls back into the LO) | specified: vault, config and price-adapter callbacks not covered |
| LO-18 | `check_LO_18_epochCompletion` | specified: empty-registry clause not covered |
| LO-19 | `check_LO_19_commitmentLiveness` | proven (empty queues) |
| LO-21 | `check_LO_21_epochCompletesDespiteFailures` | proven, assuming LO-23 |
| LO-23 | `check_LO_23_depositUnblocksSettlement`, `check_LO_23_depositAnyPhase` | proven (fixed in #311, see below) |

Not attempted yet: LO-11 (leaf-by-leaf fold order), LO-17 (clause d), LO-20 (queues, recipient behaviour), LO-22 (fuzz).

### Finding and fix: protocol/LO-23 (#311)

A sell inside the slippage tolerance that delivers less than its estimate is accepted. At the BuyingLeg to
ProcessVaultOperations step the realised delta is subtracted from `bufferAmount`; if the buffer is smaller, the call
reverts on underflow and the epoch cannot leave BuyingLeg. That was only recoverable by an upgrade because
`depositLiquidity` was Idle-only. Fix: `depositLiquidity` is now accepted in every phase (no stored commitment is
changed by it), so the buffer can be topped up and the same settlement call
then succeeds. Proven in Halmos (settlement succeeds iff `buffer >= shortfall`; after a deposit of the missing amount it
succeeds with a zero buffer) and tested against the real contracts in `test/SettlementBufferShortfall.test.ts`.

### Tool notes

- `hevm.prank` applies to the next call, and a `new Contract()` counts as a call: create first, prank after.
- A symbolic size that becomes an array length or memory offset (`NotConcreteError`) must be dispatched as literals
  (`if (size == 1) f(1); else f(2);`). Several proofs do this.
- Symbolic `mulDiv` operands time out: leg estimates are concrete, the tolerance and reported amounts are symbolic.
- Run time (Apple Silicon, one `--function` each): all rows not listed below finish in under 30 s; LO-07 ~3 min, LO-12 ~6 min,
  LO-16 ~10 min, LO-21 ~13 min, `check_LO_06_legMidState` ~24 min (1383 paths). Run them separately and in parallel; they share one build,
  so start one first and the others after its build finished.
- Mutation check: eight deliberate contract mutations (no `whenNotPaused`, epoch counter bumped twice, vault window index not
  advanced, buy approval not cleared, `updateMinibatchSize` not Idle-gated, failed list not cleared, guardian allowed to
  unpause, commitment sealed one vault early) and a phase write from `setSlippageTolerance` were each caught by the proof that
  covers them (LO-04, LO-10, LO-13, LO-15, LO-09, LO-18, LO-02, LO-19, LO-07).
