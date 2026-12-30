# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [2.9.2] - 2026-12-30

### Changed

- The vendored SP1 v5.0.0 verifier and gateway (`contracts/sp1-contracts`) are removed. Tests deploy the v6.1.0 verifier
  from `succinctlabs/sp1-contracts`, pinned by commit. The release ABI archive no longer contains `SP1Verifier`,
  `SP1VerifierGateway`, `ISP1VerifierGateway` or `Groth16Verifier`. No production contract changes.

### Security

- `pnpm` overrides move the development dependencies `cross-spawn`, `minimatch` and `glob` to patched versions
  (GHSA-ghv9-86vm-4v8m, GHSA-w3gc-668g-rf8f, GHSA-m6qr-m48x-3xhh, GHSA-c859-jr93-m5j4, GHSA-g3hv-75wg-m249,
  GHSA-qxr8-q827-836c).
- `minimatch` 11.x moves to 11.0.25 (GHSA-p9q2-3w37-w9wr). That release and its dependency
  `@isaacs/nonrecursive-glob-match` 1.1.13 are exempted from `minimumReleaseAge`.
- The CI workflow token is read-only by default; only the ABI publishing job can write repository contents.

## [2.9.1] - 2026-12-22

### Fixed

- `OrionVault`: the holder access-control check (`_holderAccessControlAllows`, used by `fulfillDeposit`,
  `requestDeposit`, `claimShares` and `maxDeposit`) is now a gas-capped (100,000) low-level `staticcall` that reads at
  most one word. A reverting, gas-burning, empty, malformed or oversized answer, or missing code, counts as "not
  allowed". During settlement the shares are then escrowed as a share claim instead of blocking
  `ProcessVaultOperations`. Share transfers still call the holder access control directly.
- `OrionVault`: vault creation and `updateFeeModel` reject performance and management fee rates above 10,000 bps.

## [2.9.0] - 2026-11-21

### Changed

- **Breaking (repository layout):** `PriceAdapterRegistry` moved from `contracts/price/PriceAdapterRegistry.sol` to
  `contracts/PriceAdapterRegistry.sol`. Contract name, ABI, storage layout and behavior are unchanged; only the Solidity
  source path (and therefore the artifact path under `artifacts/contracts/`) changed. The `contracts/execution/` and
  `contracts/price/` directories no longer exist.

### Removed

- **Breaking:** all execution and price adapter implementations moved to the sibling `protocol-adapters` repository
  (`@orion-finance/adapters`): `ERC4626ExecutionAdapter`, `UniswapV3ExecutionAdapter`, `ChainlinkPriceAdapter`,
  `ERC4626PriceAdapter`, `UniswapV3PoolPriceAdapter`, plus their mocks and adapter-specific tests. This repository keeps
  the core contracts and the interfaces adapters implement (`IExecutionAdapter`, `IPriceAdapter`,
  `IPriceAdapterRegistry`, `IOrionConfig`, `ErrorsLib`, ...).
- Adapter ABIs and bytecode are no longer published from this repository's `abis-v*` releases; they are published from
  `protocol-adapters`.
- `@chainlink/contracts`, `@uniswap/v3-core` and `@uniswap/v3-periphery` dependencies, the `.pnpmfile.cjs` Chainlink
  dependency-trimming hook, and the obsolete `.trivyignore.yaml` entries for the transitive OpenZeppelin 3.4.2 sources.
- `ErrorsLib.InvalidAdapter`, `InvalidPrice`, `StalePrice` and `PriceOutOfBounds` are kept even though no core contract
  reverts with them: they are raised by adapters and integrators decode these selectors from registry and orchestrator
  reverts.

## [2.8.1] - 2026-10-03

### Changed

- Removed `setVaultBeacon` from transparent and encrypted vault factories. Beacon is fixed at factory initialize; vault
  upgrades use `UpgradeableBeacon.upgradeTo` so existing and new vaults share one implementation lineage. Removed unused
  `VaultBeaconUpdated` event.
- Defense-in-depth reentrancy hardening: `depositLiquidity` and `claimVaultFees` are `nonReentrant`;
  ProcessVaultOperations sets Idle only after the vault fulfill loop so `isSystemIdle()` stays false during
  deposit/redeem settlement.
- Buffer deltas in `depositLiquidity`, `withdrawLiquidity`, and buy-leg settlement go through `SafeCast`. Amounts above
  `2^255 - 1` revert instead of inverting the buffer sign. `type(int256).min` reverts `SafeCastOverflowedIntToUint`
  instead of panicking on negation.

### Added

- Events on previously silent admin setters: `HpkePublicKeyUpdated`, `EpochDurationUpdated`,
  `ExecutionMinibatchSizeUpdated`, `MinibatchSizeUpdated`, `CommitmentMinibatchSizeUpdated` (for off-chain monitoring of
  privileged parameter changes).
- Accounting tests proving queued `fulfillDeposit` mints with `Math.Rounding.Floor` (dust under high NAV → 0 shares;
  floor ≠ ceil when remainder nonzero).
- Regression PoCs for CEI hardening (`test/reentrancy/CeiHardeningRegression.test.ts`): nested `depositLiquidity` via
  hook token, fee-manager cross-entry during `claimVaultFees`, and Idle-gated `depositLiquidity` mid-`fulfillRedeem` on
  a legacy Idle-before-fulfill twin vs production guards.
- Regression PoC for signed buffer casts (`test/math/UnsafeSignedCastRegression.test.ts`): a legacy twin accepts
  `depositLiquidity(type(uint256).max)` and shrinks the buffer by 1, while production reverts
  `SafeCastOverflowedUintToInt`. Oversized `withdrawLiquidity` transfers nothing on either path.

## [2.8.0] - 2026-10-02

### Changed

- **BREAKING:** `IOrionTransferAccessControl.canTransferShares` is now
  `(address from, address to, uint256 value, bytes data)`. Vault `_update` passes the real transfer triple so secondary
  P2P can enforce ModularCompliance-style pair/amount rules without ABI-decoding ERC-20 calldata.
- Transfer ACL ERC-165 interface ID changes with the new selector. Upgrade vault implementations and redeploy transfer
  ACL contracts in the same release window; old ACLs cannot be set on the new vault.

Versions prior to 2.8.0 were not tracked in this changelog.
