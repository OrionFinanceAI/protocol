# Formal verification of the Orion protocol contracts: overview for reviewers

This page is for auditors and integrators. The engineering log, with run times, harness details and tool notes, is
[`README.md`](README.md); the full list of properties is [`PROPERTIES.md`](PROPERTIES.md) (generated from
[`properties.yml`](properties.yml), the source of truth).

## What the proofs are

The contracts in `contracts/` are checked with [Halmos](https://github.com/a16z/halmos), a bounded symbolic execution
tool: a test is run with symbolic callers, selectors, arguments, time and token behaviour, and the solver either finds
an input that breaks an `assert` or shows that none exists **within the recorded bounds**. Consequences for a reader:

- **"Proven" means proven within the bounds in the catalogue row** (number of vaults, assets, queue lengths, call depth,
  figure ranges). It is not an inductive proof over every reachable state, and nothing is claimed beyond the bounds.
- A rule that says "only X can do Y" is accompanied by a control showing X can, so the rule is not vacuous. Every proof
  was also run with a deliberate `assert(false)` at the end (reachability) and against planted contract mutations
  ([Mutation testing](#mutation-testing)).
- Hostile counterparts (adapters, price feeds, holder access-control contracts, vaults, tokens) are modelled by symbolic
  mock contracts inside the tests, so properties that must hold against them carry no assumption about them.
- The Solidity under test is the code in `contracts/` at the commit the proofs ran against; the specs, the catalogue and
  the contracts are one commit. Pull requests are checked against the catalogue and the fast proofs; the slow proofs,
  the model-build proofs and the mutation tests run weekly and on demand
  ([Continuous integration](#continuous-integration)).

## What is covered

| Area | Subject                                                                                    | Properties |
| ---- | ------------------------------------------------------------------------------------------ | ---------- |
| CFG  | `OrionConfig`: roles, idle gating, wiring, vault cap, registry consistency, ownership      | 13         |
| REG  | `PriceAdapterRegistry`: access, price semantics, price fallback                            | 3          |
| UPG  | Upgrade authorisation, initialisers                                                        | 4          |
| LO   | `LiquidityOrchestrator`: phase machine, legs, failure isolation, buffer and fee accounting | 24         |
| CUS  | Custody: underlying solvency, per-vault isolation, entrypoint and epoch conservation       | 8          |
| COM  | Epoch state commitment and public values of the proof program                              | 6          |
| VLT  | Vaults: roles, request queues, escrows, settlement, rounding, intent validity              | 19         |
| FEE  | Fee schedules, rate bounds, vault and protocol fee accounting, high-water marks            | 7          |

Counts are those of `properties.yml` at the time of writing; `PROPERTIES.md` is authoritative.

## Run it

```bash
foundryup --install v1.5.1
python3.12 -m venv formal/.venv && formal/.venv/bin/pip install -r formal/requirements.txt   # Halmos 0.3.3 and its solvers
pnpm install --frozen-lockfile                                                                # OpenZeppelin sources

python3 -I formal/scripts/ci.py run fast                          # the proofs CI runs on every pull request
python3 -I formal/scripts/ci.py run slow --id <Contract>.<proof>  # one of the long proofs (minutes to an hour each)
python3 -I formal/scripts/ci.py run model --id <Contract>         # proofs with symbolic mulDiv operands (model build)
formal/.venv/bin/halmos --contract <Contract> --function <name>   # any single proof directly
python3 -I formal/scripts/mutate.py run <mutant-id>               # one planted mutation (see formal/mutations.json)
```

Do not run a bare `forge build` before Halmos (see the gotchas in [`README.md`](README.md)).

## Continuous integration

`.github/workflows/formal.yml`:

- **Every pull request and push to `main`:** the catalogue checks (catalogue against the test sources, generated table
  up to date, every proof in the CI manifest, every mutation still applicable) and the **fast proofs**. Any proof that
  does not `PASS`, or does not run, fails the job.
- **Weekly (and on demand):** every slow proof and each model-build contract in its own job, then all planted mutations,
  one job each, and a mutation score. A surviving or unfinished mutant fails the score job.

The workflow is only a gate once its jobs are required status checks of the protected branch.

## Assumptions

Properties list what they rely on in `assumes`: either another property of this repository (`protocol/<ID>`) or one of
the following named `external:` assumptions about components this repository does not contain or cannot verify.

| Assumption                           | Meaning                                                                                                                                                                                                                       |
| ------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `erc20-standard`                     | The underlying token has no transfer fee, no rebasing, no transfer hooks and an honest `balanceOf`.                                                                                                                           |
| `openzeppelin-math-muldiv-correct`   | `Math.mulDiv` returns `floor(x * y / d)` (or reverts on `d == 0` or a result above `2^256 - 1`). The model build replaces it by an exact model for products below `2^256`; its fidelity is fuzz-tested (`MathModelFuzzTest`). |
| `keccak256-collision-resistant`      | Equal hashes imply equal preimages (used for the epoch commitment).                                                                                                                                                           |
| `sp1-verifier-sound`                 | `verifyProof` accepts only proofs of the committed program with the given public values.                                                                                                                                      |
| `sp1-guest-commitment-honest`        | The proven program computes its outputs exactly as specified from the committed inputs.                                                                                                                                       |
| `sp1-guest-buffer-accounting`        | The proven `bufferVariation` and fees conserve underlying across the epoch.                                                                                                                                                   |
| `sp1-guest-leg-order-stable`         | After a failed leg entry the re-proved leg arrays keep already executed positions.                                                                                                                                            |
| `sp1-guest-skips-failed-tokens`      | Tokens in the failed list are excluded from re-proved legs.                                                                                                                                                                   |
| `execution-adapter-reports-honestly` | An execution adapter's reported amounts equal the balance deltas it caused.                                                                                                                                                   |
| `automation-registry-live`           | Some authorised caller keeps calling `performUpkeep` while an epoch is open.                                                                                                                                                  |
| `vault-factories-honest`             | Factories register each vault under the correct type, once.                                                                                                                                                                   |
| `vault-beacon-upgrade-governed`      | Vault implementation upgrades go through a governed beacon owner.                                                                                                                                                             |
| `buffer-topped-up-when-blocked`      | When a buffer settlement is blocked by a shortfall, someone calls `depositLiquidity`.                                                                                                                                         |

The SP1 guest program (buffer skim, rebalancing and fee computation) is **outside this repository**; its behaviour
enters only through the `sp1-*` assumptions and is verified with the guest.

## Modelling choices that affect how to read a result

- **`mulDiv` model.** Proofs whose figures are symbolic multiplications and divisions run in the `model` build, where
  `formal/model/Math.sol` replaces OpenZeppelin's `Math`. The model is exact for products below `2^256` and reverts
  above it, so those proofs cover figures in that range (stated per row) and not the 512-bit path.
- **Lemma instances.** Some nonlinear arithmetic proofs (share round trips, the redemption sum bound) are too hard for
  the solver as one query. They are proved from separately proved arithmetic lemmas (floor and cancellation facts) that
  are passed to the solver as assumptions in the composite test; each lemma is itself a proof in the same file.
- **Concrete setup, symbolic call.** Settlement proofs start from a seeded vault with concrete queued amounts and take
  the totals, amounts, caller, selector, batch size, denylist and access-control behaviour symbolic. "Any call" proofs
  only cover what their prepared state lets the call reach (VLT-06 and VLT-08 use a state with queued redemptions, an
  escrowed share claim, a queued deposit and recorded total assets).
- **Contract mutations are curated, not exhaustive.** They show that each proof can fail on the bug class it targets;
  they do not show the absence of other bugs.

## Known limitations

- **Nothing is left `specified`.** `UPG-04` compares layouts with the mainnet baseline
  `formal/upgrade/mainnet-baseline.json`; after a release is deployed, regenerate it with `upgrade_layout.py baseline`,
  review the diff and commit.
- **Fuzz, not proof:** `LO-22` (slippage arithmetic) is a Foundry fuzz test, so is the events half of `LO-14` (Halmos
  cannot observe the events of a reverted frame; the state effects are proven), and the fidelity of the `mulDiv` model
  is fuzz-tested.
- **Bounded.** Typically 2 vaults, 2 to 3 assets, queues of 1 to 3 requests and one to a few calls. Longer sequences,
  more vaults and unbounded queues are not covered. The general inductive form of the custody invariant (`CUS-01`) is
  not claimed. `VLT-18` is proved for two holders and for the whole supply; the extension to any number of holders is by
  induction on a proved lemma and is not machine-checked.
- **Out of scope:** the SP1 guest program, the verifier contract, the vault beacon's governance, deployment
  configuration, gas, economic and market properties (slippage losses, price manipulation), encrypted-vault
  confidentiality, and any contract outside `contracts/` (including `contracts/test/`).
- **Encrypted vaults** are exercised where a property needs both kinds (registry properties); the share accounting and
  fee proofs are for transparent vaults, and the encrypted vault shares the accounting code through `OrionVault`.

## Mutation testing

`formal/mutations.json` lists planted contract mutations, each with the proofs that must fail on it (a mutant is
_caught_ when one of them fails). `python -I formal/scripts/mutate.py run <id>` applies one to a temporary copy and runs
those proofs; the weekly workflow runs all of them and reports `caught / total` as the mutation score, kept as a
workflow artifact for each run. A mutant that survives means a proof does not detect the bug it was written for and is
treated as a failed property.

## Reporting a problem

Open an issue in the public repository with the property ID (`protocol/<AREA>-<NN>`), the commit and, if you found a
counterexample, the Halmos output. A violated property is recorded in the catalogue with status `violated` and a
regression test before any contract changes.
