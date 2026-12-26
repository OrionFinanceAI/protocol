# Formal verification (Halmos)

Bounded symbolic execution of the core contracts with [Halmos](https://github.com/a16z/halmos). Hardhat stays the
primary toolchain; this directory adds a Foundry-compatible build next to it. Tracking issue: #295 (spike: #297).

> **Reviewers (auditors, integrators): start with [`OVERVIEW.md`](OVERVIEW.md)**: assumptions, limitations, how to run and what CI checks.
>
> Status: every area of the catalogue is proven within recorded bounds with no row left unproven, see
> [`OVERVIEW.md`](OVERVIEW.md#known-limitations). The sections below are the working log of each issue (#297 onwards).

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
- Other hostile parties in `LoBase.sol`: `FormalPriceAdapter` (valid price, calls back while it is queried; the registry reads it
  through a `view` interface, so its callbacks run in a static context), `FormalVault` (every function the LO calls on a vault
  during an epoch, benign answers, calls back first (except `manager()`, see the tool notes); its own manager, so it passes the manager check of `removeOrionVault`;
  registered through the factory role, `vault-factories-honest`) and `FormalHolderAcl` (answers true, false, reverts, returns
  nothing, returns 4096 bytes, or returns the word 2). The underlying is a denylist-capable ERC-20 (`MockBlacklistUnderlying`).
- A decommissioned vault and an empty registry are reached through the real flow (`removeOrionVault`, then an epoch whose final
  vault state is empty). The LO-08 "never had a vault" case uses `LoEmptyRegistry.halmos.t.sol` (zero vaults at deployment).
- LO-11 recomputes the commitment independently from the public getters (leaf fields, left fold, asset fold, protocol-state
  tuple) and reads the two commitment-cursor slots of the LO with `hevm.load` (slots 26 and 27, see `LoBase.sol`; a layout change
  makes the proof fail, it cannot make it pass).
- Multi-call proofs model the guest after a failure: the re-proved legs drop the failed tokens and keep the executed prefix
  (`external:sp1-guest-skips-failed-tokens`, `external:sp1-guest-leg-order-stable`).

| Row | Test | Result |
| --- | ---- | ------ |
| LO-01 | `Probe.halmos.t.sol::check_LO_01_pause_onlyAdminOrGuardian` | proven |
| LO-02 | `check_LO_02_unpause_onlyOwner` | proven |
| LO-03 | `check_LO_03_ownerOnlyEntrypoints`, `check_LO_03_zeroAndRangeRejected` | proven |
| LO-04 | `check_LO_04_performUpkeep_gating` (+ control) | proven |
| LO-05 | `check_LO_05_callbackGating`, `check_LO_05_callbackGatingDecommissioned` (one decommissioned vault, one registered) | proven |
| LO-06 | `check_LO_06_pairsAlongEpoch`, `check_LO_06_legMidState`, plus the leg and window proofs | proven |
| LO-07 | `check_LO_07_phaseWrittenOnlyByPerformUpkeep` (symbolic calldata, every phase, `upgradeToAndCall` excluded: UPG-02) | proven |
| LO-08 | `check_LO_08_idleStartsIffDue`, `LoEmptyRegistry.halmos.t.sol::check_LO_08_emptyRegistry` (registry that never had a vault: only the next update time moves). After an epoch that decommissioned every vault the due call also discards the previous epoch's vault list: the row's statement says so and `check_LO_18_emptyRegistry` proves it | proven |
| LO-09 | `check_LO_09_adminSettersFrozenWhenNotIdle` (+ control) | proven |
| LO-10 | `check_LO_10_epochCounterStep` (+ the assertion in the LO-07 proof) | proven |
| LO-11 | `check_LO_11_commitmentCursor` (non-empty deposit queues, sizes 1..2: cursor, running fold and sealed commitment against the independent recomputation) | proven |
| LO-12 | `check_LO_12_legStep` | proven under `sp1-guest-leg-order-stable` |
| LO-13 | `check_LO_13_vaultOperationsWindows` | proven (empty queues; non-empty queues in LO-20) |
| LO-14 | `check_LO_14_failureIsolation`, `check_LO_14_epochDeltaIsolated` (after a failing entry the final buffer is the initial buffer: no epoch delta survives), `LoEvents.fuzz.t.sol::testFuzz_LO_14_eventsOfRevertedFrame` (Foundry fuzz, 10000 runs: a failed entry leaves only `EpochProtocolStateHashed` and `EpochStateCommitted`, a successful one its executed event) | proven; the events part is randomised testing because Halmos has no log cheatcode |
| LO-15 | `check_LO_15_approvalsCleared` | proven |
| LO-16 | `check_LO_16_reentrantAdapter_to{Lo,Config,Vault}`, `check_LO_16_reentrantPriceAdapter_to{Lo,Config,Vault}`, `check_LO_16_reentrantVault_to{Lo,Config,Vault}`, `check_LO_16_reentrantVault_removeSelf` | proven, see the scope below |
| LO-17 | `check_LO_17_depositMovesOnlyBuffer` (a), `check_LO_17_ownerWithdrawals` (b, c), `check_LO_17_epochSettlement` (d), `check_LO_17_changedOnlyThroughEntrypoints` (every other entrypoint) | proven for the bounds listed in the row |
| LO-18 | `check_LO_18_epochCompletion`, `check_LO_18_emptyRegistry` | proven |
| LO-19 | `check_LO_19_commitmentLiveness` | proven (empty queues; queues in LO-11) |
| LO-20 | `check_LO_20_vaultOperationsLiveness` (redeem and deposit queues, a symbolic denylisted recipient, six holder-ACL behaviours) | proven, assuming the LO holds the redemption funds (`sp1-guest-buffer-accounting`) |
| LO-21 | `check_LO_21_epochCompletesDespiteFailures` | proven, assuming LO-23 |
| LO-22 | `LoSlippage.fuzz.t.sol::testFuzz_LO_22_*` (Foundry fuzz, 10000 runs each) | covered as its method states (randomised testing, not a proof) |
| LO-23 | `check_LO_23_depositUnblocksSettlement`, `check_LO_23_depositAnyPhase` | proven (fixed in #311, see below) |

Scope of LO-16. The adapter, price-adapter and vault each call back into the LO, the config or a vault with arbitrary calldata
(`svm.createCalldata`, `upgradeToAndCall` excluded). Checked after the call: every call of the epoch still succeeds, the phase pair is
an allowed one, the epoch counter moves only when the epoch ends, the buffer changes only at the settlement, the failed list and the
approvals are clean, and no vault leaves the registry or starts decommissioning (`removeSelf` is the directed instance of that
last check). The hostile execution adapter and the hostile vault hold funds and an allowance, so `depositLiquidity` is reachable.
Excluded: for a callback made by a registered vault, `returnDepositFunds`, `transferVaultFees` and `transferRedemptionFunds`
(a registered vault may be paid out of the LO balance by design, which is why `vault-factories-honest` is an assumption of the
row). Not covered: a callback that reaches `performUpkeep` itself is rejected by the caller gating (LO-04) before `nonReentrant` is
reached; that gate is proven separately, not through the callbacks.

LO-17 (d) is exact for an epoch with one sell and a symbolic `bufferVariation`, `epochProtocolFees` and reported amount; the full
custody relation (every fill against its estimate, with balances) is #298.

CUS-08 (#298, `LoAccounting.halmos.t.sol`): `FormalMovingAdapter` really moves the tokens and reports exactly what moved
(`execution-adapter-reports-honestly`). One epoch with a sell and a buy, each filling anywhere from 0 to twice the estimate or
failing, and a symbolic `bufferVariation`. The LO balance moves by the estimate plus delta per completed entry, a failed entry
moves nothing, the buffer is untouched until the settlement and then changes by `bufferVariation` plus the sum of the deltas,
once. Mutations caught: sell sign, buy sign, delta applied twice, a failed entry leaking into the delta. The balance
relation of the whole epoch (all components, `mulDiv` outcomes) is the rest of #298.

### Proofs: custody (#298)

`formal/test/LoCustody.halmos.t.sol` (CUS-01, 02, 03, 05, 06, 07) and `LoAccounting.halmos.t.sol` (CUS-08).

- **Base state** (`_custodyBase`), reached through real calls: buffer funded, two deposits fulfilled in one epoch whose payload
  conserves the underlying (portfolios in underlying and asset B, a vault fee, protocol fees), then two new deposits queued.
  S_U (CUS-01) and S_B are asserted to be exactly 0 there.
- **CUS-05**: symbolic calldata and caller against the LO, each vault and the config, in Idle and StateCommitment: S_U and S_B
  are unchanged. Callers are never the vaults themselves (a vault pays out of the LO only through its own code). The commitment
  steps up to the seal are a separate proof.
- **CUS-06**: a complete epoch from the base state: deposits fulfilled and vault fees accrued; with a redemption (payout from the
  vault's own formula); with a sell filling 0 to twice its estimate or failing (the difference lands in the buffer). S_U is 0
  again with tolerance 0. The payload is constrained only by `sp1-guest-buffer-accounting` (what it re-attributes sums to what
  it fulfils). In the default build the vault figures are concrete and only `f` (and the fill) are symbolic, because
  `updateVaultState` prices a share with `mulDiv`. `check_CUS_06_epochConservationSymbolic`
  (`LoCustodyModel.halmos.t.sol`) makes the figures symbolic (buffer variation, fees, portfolio and share amounts, each below
  1e15) in the `model` build, where `formal/model/Math.sol` replaces OpenZeppelin's `Math` and `mulDiv` is `x * y / d`:
  exact for products below 2^256, reverting above it, so the proof covers those products only (the 512-bit path and overflow
  behaviour are not covered by the proof). Fidelity of the model against the real library, including all four rounding modes, is
  checked by `MathModelFuzzTest`. Run:
  `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --solver cvc5-int --solver-timeout-assertion 600s --contract LoCustodyModelHalmosTest --function check_CUS_06_epochConservationSymbolic`
  (about 8 minutes, 167 paths; the default solver times out) and
  `forge test --root . --out formal/out-forge --cache-path formal/cache-forge --match-contract MathModelFuzzTest --fuzz-runs 100000`.
  The test assumes the build is the model build (`halmos.toml` excludes this contract from the default run; if it is selected in the default build every path is pruned and Halmos reports an ERROR, `revert-all`, which is not a proof). Mutations caught: `bufferVariation`
  applied twice, its sign flipped; a wrong model (`+1` on remainder above 1) is caught by the fuzz test.
- **CUS-01** is a bounded form of the invariant, not a proof over every state: S_U >= 0 in the base state (and exactly the
  donation after a donation), kept by every entrypoint (CUS-05) and every epoch (CUS-06). The base is reached from deployment
  by the base sequence; no decommissioned vault. Two further proofs in the `model` build (`LoCustodyModel.halmos.t.sol`) make
  the base state symbolic in one figure and run an epoch with a fully symbolic payload: `check_CUS_01_symDonationEpoch` (the
  donation to the LO is symbolic, S_U equals it before and after) and `check_CUS_01_symBufferEpoch` (the buffer funding is
  symbolic). Both pass in about 6 minutes with `--solver cvc5-int`. **Not proven:** symbolic queued deposits
  (`r0` symbolic: timeout at 139 paths, 600 s per query), the buffer and donation symbolic together (timeout, 185 paths), and
  two chained fully symbolic epochs (no result after more than two hours). A general inductive step over arbitrary states
  would need the vaults' queue and share accounting as part of the invariant (VLT rows of #299); it is not claimed.
- **CUS-04** (per-vault isolation): the LO checks only registry membership on its vault-facing functions, so isolation rests on
  the vault code; it is proven for the real transparent-vault code. From the base state, in Idle and StateCommitment, a call with
  symbolic calldata and a symbolic non-vault caller to vault0 (`check_CUS_04_callToVault0`) or vault1 (`..._callToVault1`)
  leaves the other vault's accounts (pending vault fees, pending deposits, underlying and asset B portfolio, share supply)
  unchanged and S_U unchanged; so whatever the called vault takes out of the LO comes out of its own accounts. A call to any LO
  entrypoint by a non-vault caller (`check_CUS_04_callToLo`) changes neither vault's accounts. What a vault may take from its
  own accounts (cancel bounds, fee claims, redemption payouts) is the content of VLT-13, FEE-06 and VLT-14 (#299), which are
  listed as assumptions. A registered vault with arbitrary code is outside this proof (the vault beacon is governed). Run time
  7 to 23 minutes each. Mutation caught: the cancel path refunding one unit too much.
- **CUS-02**: for each class of caller (other, owner, registered vault, registry) the balances of underlying, B and C do not
  decrease except through that class's whitelisted entrypoints; an adapter that takes its whole allowance moves at most the
  approved amount (buy: floor(est * 10500 / 10000) at 500 bps; sell: the leg amount). A decommissioned vault (reached through the real flow) may take funds only through the payouts and `withdraw`, and no other caller can use `withdraw`.
- **CUS-03**: arithmetic and zero-amount reverts of deposit, withdraw and claim. **CUS-07**: S_B (asset B) and S_C are 0 at rest
  and exact under donation; entrypoint and epoch preservation of S_B is asserted inside the CUS-05 and CUS-06 proofs.
- **Not done:** the general inductive form of CUS-01 (see above).
- **Out of scope (moved):** the buffer skim rules (target ratio, rounding of the skim and of its pro-rata split) are computed by
  the SP1 guest, not in this repository, and are verified with the guest. Here only `setTargetBufferRatio` bounds the ratio
  (1..500 bps, LO-03), `bufferVariation` is applied exactly as given (CUS-06, LO-17), and the guest's accounting is the assumption
  `external:sp1-guest-buffer-accounting`.
- Mutations caught: `depositLiquidity` credits one extra, `withdrawLiquidity` does not debit the buffer, `returnDepositFunds`
  open to everyone, the approval cap one above, `claimProtocolFees` not debiting the fees, `bufferVariation` applied twice, vault
  fees not accrued, the epoch delta dropped at the settlement, `withdraw` open to everyone.
- Run time: CUS-05 against a vault or the config 20 to 23 minutes each, against the LO 7 minutes, CUS-02 1 to 2 minutes each, the
  rest under 30 seconds.

### Proofs: access control, configuration, registry, upgrades (#301)

Files: `test/Cfg.halmos.t.sol`, `test/CfgRegistry.halmos.t.sol`, `test/Upg.halmos.t.sol`. Common bounds: 2 vaults (transparent and
encrypted kinds where the property needs both), 3 whitelisted assets (underlying plus two hostile-adapter assets), all five
phases where the property is phase dependent, symbolic callers that are never `address(0)` (the guardian is `address(0)` until
set, so a zero sender would pass the guardian check, which is not an attacker model). `upgradeToAndCall` replaces the logic of a
proxy, so every proof that calls arbitrary selectors excludes it; its gate is UPG-02.

- **CFG-05 (wiring happens once)** and **CFG-08 (underlying stays whitelisted)** come first because the external adapters rely
  on them. `check_CFG_05_wiringOnce` starts from a bare config: the first call of each of the four wiring setters succeeds
  exactly when the argument is non-zero (and, for the two factory setters, the system is Idle); the second call always reverts.
  The statement says the second call reverts with `AlreadyRegistered`. That is the revert for `setLiquidityOrchestrator` and
  `setPriceAdapterRegistry`. For `setVaultFactory` and `setEncryptedVaultFactory` called outside Idle the idle check comes
  first and the revert is `SystemNotIdle`; in Idle it is `AlreadyRegistered`. Both are proven, the statement is unchanged, and
  this is reported as a precision note rather than a violation. `check_CFG_05_deployedWiringImmutable` does the same on the
  fully wired protocol. `check_CFG_08_underlyingStaysWhitelisted` runs one arbitrary config call (any selector, owner,
  guardian, factory, LO or stranger) from five prepared states and asserts the underlying is still whitelisted; with
  `check_CFG_08_removeUnderlyingReverts` this gives the invariant at depth 1 from each prepared state. A depth-2 sequence did not
  finish and was replaced by this inductive form.
- **CFG-02, 03, 04, 13 (who may call what)**: `check_CFG_02_ownerOnlyEntrypoints` for the 14 listed entrypoints with symbolic
  arguments, `check_CFG_02_unprivilegedCallerChangesNothing` for a fingerprint of every config getter against any selector from
  a caller with no role, `check_CFG_03_ownerOrGuardianOnly`, `check_CFG_04_idleGate` (all five phases, each listed setter),
  `check_CFG_13_addOrionVaultGated` and `..._lifecycleCallbacksGated`. Each has a control that the documented role does succeed,
  so the revert checks cannot pass for an unrelated reason.
- **CFG-06, 07, 09, 10, 11 (registry shape)**: two-step sequences over the registry operations. CFG-07 assumes honest factories
  (one address is never registered under both kinds).
- **CFG-12 (ownership)**: a symbolic (owner, pendingOwner) pair reached through real calls, then one arbitrary non-upgrade call.
  `acceptOwnership` by a pending owner equal to the owner clears the pending slot without changing the owner, which the rule
  covers.
- **REG-01 and bindings mid-epoch**: `setPriceAdapter` is reachable only from the config (`check_REG_01_onlyConfig`), and any
  config call in phases 1 to 4 leaves the registry and the LO adapter bindings unchanged
  (`check_REG_01_noAdapterSwapOutsideIdle`; adapters are only rebound in Idle).
- **UPG-01, 02, 03**: timelock setter rules on the five contracts, upgrade gate on the five UUPS contracts, initialisers: the
  implementations are never initialisable and a proxy initialises once (including the vault implementation and proxies).
- **Not done:** UPG-04 (storage layout compatibility between releases) is structural and needs a release baseline, it stays
  `specified`. REG-02 (`getPrice` semantics) was proven later, see below.
- Mutations caught (planted in a throwaway copy, `contracts/` untouched): `setMaxFulfillBatchSize` without `onlyOwner`, owner bypass of
  an active timelock, `setMinRedeemAmount` open, idle check removed from `setMaxFulfillBatchSize`, wiring setter without
  `AlreadyRegistered`, vault cap off by one, `setMaxOrionVaults` below the length allowed, progress set not cleared,
  underlying removable, failed tokens ignored, manager vaults not marked, `removeOrionVault` open, owner backdoor function,
  `addOrionVault` gate removed, LO callback gate removed, `setPriceAdapter` open, `addWhitelistedAsset` outside Idle, timelock
  setter open, `_authorizeUpgrade` open, registry initialisers not disabled.
- Run time: most under 2 minutes; `check_CFG_02_unprivilegedCallerChangesNothing` 5.5 min, `check_CFG_07_registryConsistency`
  5.7 min, `check_CFG_08_underlyingStaysWhitelisted` 6 min.

### Proofs: epoch state commitment and public values (#300)

File: `test/Com.halmos.t.sol`; the encoding is specified in [`COMMITMENT.md`](COMMITMENT.md). The verifier is replaced by a
stand-in with a reject mode and a strict mode (`FormalVerifier`); `external:sp1-verifier-sound` is the assumption that the real
one accepts only valid proofs for the vkey. Bounds: 2 vaults, 3 assets, one call, the three execution phases for the input and
output checks.

- **COM-01 (input binding, replay)**: `check_COM_01_inputBinding` (success iff the input commitment equals the stored one;
  otherwise `CommitmentMismatch` and no state change). `check_COM_01_replayAcrossEpochs` runs the public values of one epoch
  against the next: accepted iff the two stored commitments are equal. The solver cannot show that two different states
  hash differently; that is the keccak assumption, handled in COM-05.
- **COM-02 (output binding)**: success iff the output commitment equals `keccak256(abi.encode(states))`.
- **COM-03 (proof check)**: the verifier is called with the current vkey and the exact public values and proof bytes, and a
  rejecting verifier makes `performUpkeep` revert.
- **COM-04 (writes)**: the commitment is written by the seal and by the leg-failure re-derivation and by nothing else
  (`check_COM_04_otherCallsKeepCommitment`: any LO selector other than `performUpkeep` and `upgradeToAndCall`, 657 paths, 66 s).
- **COM-05 (structure and binding)**: `check_COM_05_commitmentStructure` shows the stored commitment is the specified function of
  the getters with symbolic target ratio, risk-free rate, batch size, buffer, donation, queued deposit and a queued
  decommissioning asset. The four injectivity checks (13-field leaf, 2-word nodes and top-level triple, asset leaf, protocol
  state with 0 or 1 element per array and symbolic lengths) show equal encodings imply equal fields, so any change to a
  committed input changes the commitment up to keccak256 collisions (`external:keccak256-collision-resistant`). The protocol
  state lemma is bounded to arrays of at most one element; longer arrays follow the same length-prefixed layout (spec section 6).
- **COM-06 (snapshots, slippage)**: `check_COM_06_otherCallsKeepSnapshot` (vaults list, fee coefficients, vault fee models, epoch
  prices; 526 paths, 87 s) and `check_COM_06_slippageOutsideCommitment` (changing `slippageTolerance` does not change the stored
  commitment, #309).
- **Observations, not violations:** the commitment has no epoch counter, so replay across epochs is rejected only because the
  committed state differs; there are no domain-separation tags (separation is by position and length); the same public values
  are intentionally valid across the three execution phases of one epoch and a leg failure re-derives the commitment.
- Mutations caught: input check removed, output check removed, `verifyProof` call removed, assets hash dropped from the
  commitment, `bufferAmount` dropped from the protocol state, leg failure not re-deriving, slippage added to the protocol state,
  leaf without high-water mark, another call rewriting the commitment, another call moving a snapshot, seal not writing.

### Proofs: price feed failures (#318)

File: `test/Price.halmos.t.sol`. A symbolic feed (`FormalSymbolicFeed`) reverts, reports zero or reports a price, as the proof
chooses; prices use the registry's 14 decimals, so the registry reads them unchanged. Bounds: 2 vaults, 4 assets, one call.

- **LO-24**: whatever the feed of one asset does at epoch start, the epoch starts (`performUpkeep` succeeds and the phase is
  StateCommitment); the asset's epoch price is the feed's when it quotes and the stored one when it does not, and the other
  assets are priced live. `check_LO_24_lastPriceCarriesOver` runs two epochs: a failure keeps the last live price, a recovery
  reads live again. The `StalePriceUsed` event and the `EpochStart` prices are checked in `test/StalePriceFallback.test.ts`
  (Halmos does not read logs); the committed price is the epoch price, which the proof checks through `getAssetPrices`.
- **REG-03**: `addWhitelistedAsset` succeeds exactly when the registry can quote the asset, then stores that price; replacing
  the adapter refreshes it; a failed attempt whitelists nothing. `seedPrice` is callable by OrionConfig only, in every phase.
- Existing proofs affected: every setup now seeds prices in `addWhitelistedAsset`, so the hostile price adapters are called
  during whitelisting as well as at epoch start. All earlier suites were re-run against the change (see the PR).
- Mutations caught: no try/catch at epoch start, the catch dropping the stored price, no seeding in `OrionConfig`, `seedPrice`
  open to everyone.

### Proofs: vault share accounting, fees, rounding (#299)

Files: `test/Vlt.halmos.t.sol` (roles, synchronous paths, limits, request queue), `test/VltQueue.halmos.t.sol` (batches, escrows,
settlement, intent validity, total assets), `test/Fee.halmos.t.sol` (fee schedules, rate bounds, vault fee accounting),
`test/VltModel.halmos.t.sol` (symbolic arithmetic, model build) and the shared fixture `test/VltBase.sol`. One transparent vault,
three users with concrete queued amounts (5e6, 6e6, 7e6 of a 6-decimal underlying), seeded through the real `fulfillDeposit`.
Symbolic: callers, selectors and arguments, batch size, queue length, denylist, holder access-control behaviour (six modes),
phases, time (below 2^64), and in the model build the settlement totals and amounts.

- **VLT-09/10/11/12**: role gating (LO, config, manager, strategist), synchronous paths closed, ERC-4626 limits, in every phase
  with a symbolic caller; each revert-style proof has a control showing the permitted role succeeds.
- **VLT-04/13**: queue conservation (`check_VLT_04_onlyRequestsIncrease` runs any vault call by any caller, 846 s), deposit and
  redeem cancellation bounds in all phases.
- **VLT-05/15**: batch removal and sums (queue 1..3, batch size 1..3, `pendingRedeem(k)` for k 0..4).
- **VLT-06/07/14**: share and underlying escrow, payout isolation for all eight denylist combinations, claim once.
- **VLT-16/17**: mint-or-escrow and settlement liveness for all six holder access-control behaviours.
- **VLT-19**: intent validity for lengths 0..2 over three whitelisted tokens and one other.
- **VLT-01/02/03/08/18, FEE-05 (model build)**: exact floor formulas for offsets 0..12 and through the real settlements, no
  round-trip gain, uniform batch pricing (supply read before the first mint or burn), `totalAssets` bookkeeping, redemption bound,
  high-water-mark monotonicity. Run with
  `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --solver cvc5-int --solver-timeout-assertion 600000 --contract VltModelHalmosTest`
  (excluded from the default run in `halmos.toml`; in the default build every test reports ERROR, which is not a proof). The
  two round-trip proofs and the redemption sum bound are nonlinear: they are proved with arithmetic lemmas
  (`check_VLT_02_lemmaFloorTimes`, `check_VLT_02_lemmaCancel`, `check_VLT_18_lemmaDistribute`, `check_VLT_18_lemmaMonotone`,
  `check_VLT_18_lemmaSuperadditive`), each proved on its own and then passed to the solver as an assumption instance in the
  composite test. VLT-18 is proved for two holders and for the whole supply; k holders follow by induction on the
  superadditivity lemma but are not machine-checked as such.
- **FEE-01/02/03/04/06**: cooldown schedules with a symbolic cooldown and gaps (including replacement during a cooldown),
  rate bounds for `updateFeeModel` and factory creation, protocol fee maxima after two updates, vault fee accrual and claims.
  FEE-07 is the `pendingProtocolFees` half of LO-17 (the `check_FEE_07_*` tests call the LO-17 proofs).
- **Reach of the "any call" proofs:** a symbolic call can only change what its prepared state lets it reach. VLT-06 and VLT-08 start
  from a state with queued redemptions, an escrowed share claim, a queued deposit and recorded total assets; a first VLT-08 version
  started from an empty state, and a planted bug in `claimUnderlying` went unnoticed because the call reverted earlier. VLT-04's
  `check_VLT_04_onlyRequestsIncrease` starts from the harness state with no requests queued; its mutation check is the request-path
  ones above, not an arbitrary-call one.
- **Observations, not violations:** redemption settlement burns after the loop, so pricing with the live supply or the snapshot
  is the same there; only the deposit side needs the snapshot. `ShareHoldNotAllowed` makes a queued deposit settle into escrow
  when the manager flips the holder check between request and settlement (VLT-16/17 prove the claim path).
- Run time: everything under 4 minutes except `check_VLT_04_onlyRequestsIncrease` (14 min) and `check_VLT_15_batchSums` (3.5 min);
  model build: `check_VLT_02_assetsRoundTrip` 2.5 to 4 min, the rest seconds.
- Mutations caught (all in a throwaway copy): batch unbounded (deposits, redeems), no burn, escrow total not updated, holder
  check ignored at mint and at claim, escrow without pulling funds, claim not zeroed, escrow not recorded, live-supply pricing,
  `requestRedeem` not escrowing, `fulfillDeposit` open, `updateStrategist` open, duplicate token and weight sum unchecked,
  synchronous deposit open, `maxDeposit` ignoring the phase, cancellation refunding one unit short, fallback fee model not kept,
  cooldown boundary off by one (vault and protocol), rate caps loosened, claim not deducted, a claim touching `_totalAssets`, accrual dropping the performance
  fee, strict claim bound, deposit and redeem rounding up, redeem pricing with a shrinking supply, wrong decimals offset,
  `_totalAssets` off by one in `updateVaultState` and in `redeem`, high-water marks not raised or reset by `updateFeeModel`.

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
- A symbolic size that becomes an array length or memory offset (`NotConcreteError`, or an internal error naming the size in a
  memory offset) must be dispatched as literals (`if (size == 1) f(1); else f(2);`). Several proofs do this.
- A reverting test path passes silently: every setup call whose success matters is a low-level call followed by `assert(ok)`.
- Symbolic `mulDiv` operands time out: leg estimates are concrete, the tolerance and reported amounts are symbolic. LO-22 is
  a Foundry fuzz test for the same reason.
- A hostile contract called through a `view` interface runs in a static context and cannot write storage (no call counter,
  no depth flag there). The mutating hooks keep a depth-one flag: without it a callback that triggers its own hook recurses
  until gas runs out, which Halmos reports as a Python `RecursionError`. `FormalVault.manager()` has no callback for the same
  reason (the config calls it from `removeOrionVault`).
- Callback proofs with arbitrary vault calldata (`..._toVault`) are the slowest; the three vault-callback proofs and the three
  adapter-callback proofs take 17 to 75 minutes each when run side by side (`check_LO_16_reentrantVault_toVault` is the slowest).
- Run time (Apple Silicon, one `--function` each, others running in parallel): rows not listed below finish in under 6 minutes;
  LO-07 ~3 min, LO-12 ~6 min, LO-21 ~13 min, `check_LO_06_legMidState` ~24 min (1383 paths), LO-17 `changedOnlyThroughEntrypoints`
  ~13 min (613 paths), LO-16 price-adapter callbacks 7 to 15 min, LO-16 adapter and vault callbacks 17 to 75 min. Run them separately and in parallel; they share one build,
  so start one first and the others after its build finished (concurrent builds corrupt the cache).
- LO-22: `forge test --root . --out formal/out-forge --cache-path formal/cache-forge --match-contract LoSlippageFuzzTest --fuzz-runs 10000`
  (a separate out directory, so the Halmos build in `formal/out` is not touched). LO-14 events: the same command with
  `--match-contract LoEventsFuzzTest`.
- Mutation check. Each proof was run against a deliberate contract mutation and failed on it:
  - earlier rows: no `whenNotPaused` (LO-04), epoch counter bumped twice (LO-10), vault window index not advanced (LO-13), buy
    approval not cleared (LO-15), `updateMinibatchSize` not Idle-gated (LO-09), failed list not cleared (LO-18), guardian allowed to
    unpause (LO-02), commitment sealed one vault early (LO-19), phase write from `setSlippageTolerance` (LO-07);
  - LO-16: `removeOrionVault` without the Idle check (a vault that is its own manager decommissions itself mid-epoch),
    `depositLiquidity` without `nonReentrant` (a funded adapter deposits mid-leg);
  - LO-11: fold order swapped; LO-14: a failure that leaks its epoch delta; LO-05: `withdraw` also open to registered vaults;
  - LO-08 and LO-18: no rescheduling when the registry is empty; LO-20: no escrow when a recipient payout fails, and a holder ACL
    that reverts propagating its revert;
  - LO-17: fees applied twice at the settlement, deposit credited one too many, `withdrawLiquidity` without the Idle gate,
    `claimProtocolFees` not debiting the fees;
  - LO-22 (fuzz): buy approval cap off by one, sell accepted one below the minimum, tolerance setter without the bound.

## REG-02: `getPrice` never returns 0

`PriceModelHalmosTest.check_REG_02_neverZero` (model tier, `cvc5-int` solver: the registry divides by powers of ten, which the
default solver cannot decide in time) registers a feed with a free mode (reverting or quoting), a raw price up to 1e30 and decimals
0 to 18 (dispatched over concrete decimals). `getPrice` reverts without an adapter, reverts when the feed reverts or reports zero, and
otherwise returns the decimal-normalised price floored to 1, never 0. `check_REG_02_underlying` and `check_REG_02_control_flooredToOne`
(default build) cover the underlying and the floor. Mutations caught: the floor removed (`REG02_noFloorToOne`) and the zero check
removed (`REG02_zeroRawAccepted`). The bound on the feed's decimals (0 to 18) is a bound of the proof, not of the contract.

## UPG-04: storage layout against mainnet

`formal/upgrade/mainnet-baseline.json` holds the storage layouts of the seven upgradeable implementations that are live on
Ethereum mainnet (OrionConfig, LiquidityOrchestrator, PriceAdapterRegistry, both vault factories, and both vault implementations
behind their beacons), compiled from the Etherscan-verified sources with the recorded compiler, together with the proxy,
beacon and implementation addresses (all public). `python -I formal/scripts/upgrade_layout.py check` compares the layouts of the
current build with it: every deployed variable must keep its declaring contract, name, slot, offset and type, structs keep
their members, and new variables may only use a deployed `__gap` or follow the last variable. A rename must be listed in the
baseline's `renames`. `selftest` plants 10 invalid and 5 valid layout changes and checks they are classified correctly; a real
planted change (a variable inserted in OrionConfig) is caught. `live` checks that the chain still runs the recorded
implementations, and `baseline --config <OrionConfig proxy>` regenerates the file from the chain (read-only RPC and Etherscan
calls with `MAINNET_RPC_URL` and `ETHERSCAN_API_KEY`). The live proxy's first slots were also read and match the layout. At the
time of writing the current sources have exactly the deployed layout. The check covers storage layout only: it says nothing
about the beacon owner's process (`external:vault-beacon-upgrade-governed`).
