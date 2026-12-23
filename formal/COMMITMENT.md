# Epoch state commitment: encoding specification

This is the encoding of the epoch state commitment and of the public values, written from
`contracts/LiquidityOrchestrator.sol`. The proofs in `formal/test/Com.halmos.t.sol` (COM-01 to COM-06) and the
structural check LO-11 (`formal/test/LoPhaseMachine.halmos.t.sol`) are stated against this document. `abi.encode` is the
standard Solidity ABI encoder; `H` is `keccak256`.

## 1. Commitment

```
commitment = H(abi.encode(protocolStateHash, assetsHash, vaultsHash))      // 3 x bytes32, 96 bytes
```

It is written to `_currentEpoch.epochStateCommitment` in exactly two places:

1. at the seal, in `_processCommitmentMinibatch`, when the last vault leaf has been folded (phase `StateCommitment` to
   `SellingLeg`). It also caches `_cachedAssetsHash = assetsHash` and `_cachedVaultsHash = vaultsHash`;
2. in `_handleMinibatchLegFailure`, which appends the failed token to `_failedEpochTokens` and re-derives
   `H(abi.encode(_buildProtocolStateHash(), _cachedAssetsHash, _cachedVaultsHash))`. Assets and vaults parts are the
   cached ones from the seal. Only the protocol state part is recomputed.

## 2. Vault leaf and vaults hash

For each vault in `vaultsEpoch` (transparent vaults first, then encrypted vaults), in order:

```
leaf = H(abi.encode(
    vault,                       // address
    isEncrypted,                 // bool
    isDecommissioning,           // bool
    uint8(feeModel.feeType),     // uint8
    feeModel.performanceFee,     // uint16
    feeModel.managementFee,      // uint16
    feeModel.highWaterMark,      // uint256
    pendingRedeemsHash,          // bytes32
    vault.pendingDeposit(maxFulfillBatchSize),   // uint256
    vault.totalSupply(),         // uint256
    vault.totalAssets(),         // uint256
    portfolioHash,               // bytes32
    intentHash))                 // bytes32
```

- `pendingRedeemsHash = H(abi.encode(uint256[] redeemShares))`, the pending redeem shares returned by
  `pendingRedeemBatch(maxFulfillBatchSize)`.
- Transparent vault: `portfolioHash = H(abi.encode(address[] tokens, uint256[] shares))` and
  `intentHash = H(abi.encode(address[] tokens, uint32[] weights))`.
- Encrypted vault: `portfolioHash = H(vault.getPortfolio())` and `intentHash = H(vault.getIntent())`, over the raw bytes
  returned by the vault.

The vaults hash is a left fold starting from zero:

```
h_0 = bytes32(0)
h_{i+1} = H(abi.encode(h_i, leaf_i))          // 2 x bytes32, 64 bytes
vaultsHash = h_n
```

`h_i` is kept in `_partialVaultsHash` while the fold is in progress (minibatches of `commitmentMinibatchSize` leaves,
cursor `_commitmentBatchIndex`).

## 3. Assets hash

Over `config.getAllWhitelistedAssets()` in order, with `price = getAssetPrices(assets)[i]` (the registry price,
`priceAdapterDecimals` precision):

```
a_0 = bytes32(0)
a_{i+1} = H(abi.encode(a_i, H(abi.encode(asset_i, price_i))))
assetsHash = a_n
```

The inner leaf is `abi.encode(address, uint256)` (64 bytes), the fold node `abi.encode(bytes32, bytes32)` (64 bytes).

## 4. Protocol state hash

```
protocolStateHash = H(abi.encode(
    activeNettingFeeCoefficient,   // uint256, snapshot taken when the epoch starts
    activeRsFeeCoefficient,        // uint256, snapshot
    config.maxFulfillBatchSize(),
    targetBufferRatio,
    config.priceAdapterDecimals(),
    config.strategistIntentDecimals(),
    actualEpochDuration,
    config.getAllWhitelistedAssets(),    // address[]
    config.getAllTokenDecimals(),        // uint8[]
    config.riskFreeRate(),
    config.decommissioningAssets(),      // address[]
    _failedEpochTokens,                  // address[]
    initialEpochBufferAmount,
    bufferAmount,
    underlying.balanceOf(LO)))
```

All scalars are static words. The four arrays are dynamic: the head holds an offset, the tail holds `length` then the
elements. It is the only part that is recomputed on a leg failure, which is why `_failedEpochTokens` is in it.

`slippageTolerance` is deliberately not committed (see #309). It only moves the execution bounds used by the legs.
COM-06 proves that changing it does not change the stored commitment.

## 5. Public values and what `performUpkeep` checks

`_publicValues = abi.encode(PublicValuesStruct{inputCommitment, outputCommitment})` and the payload `statesBytes` is
`abi.encode(StatesStruct)`. `_verifyPerformData` is a pure sequence of checks:

1. `inputCommitment == _currentEpoch.epochStateCommitment`, else `CommitmentMismatch`;
2. `outputCommitment == H(abi.encode(decoded states))`, else `CommitmentMismatch`;
3. `verifier.verifyProof(vKey, _publicValues, proofBytes)`, a view call that reverts on an invalid proof.

The same public values and payload are accepted in `SellingLeg`, `BuyingLeg` and `ProcessVaultOperations` of one epoch,
because the commitment does not change between them. Re-execution is prevented by the phase and the leg cursors, not by
the commitment. A leg failure re-derives the commitment, so the old public values are rejected afterwards.

## 6. Binding argument

Let `E` be the encoding above.

1. Each hash input is an injective function of its fields (COM-05 injectivity checks, up to keccak256 collisions): the
   vault leaf (13 fields), the fold node (2 words), the asset leaf (2 words), the top-level triple (3 words) and the
   protocol state tuple (11 scalars and four arrays of bounded length). Static words have a fixed position. Dynamic
   arrays are length-prefixed, so a boundary cannot move between neighbouring arrays.
2. `check_COM_05_commitmentStructure` shows the stored commitment equals `E` applied to the on-chain getters, with
   symbolic buffer, donation, ratio, risk-free rate, batch size, deposit and a queued decommissioning asset.
3. Hence, if two states differ in any committed input, the preimages of the commitment differ, and the commitments are
   equal only on a keccak256 collision. This is the external assumption `external:keccak256-collision-resistant`. A
   solver cannot derive `H(x) != H(y)` from `x != y`, so the tests state injectivity as "equal encodings imply equal
   fields".

## 7. Properties of the encoding to be aware of

- There are no domain-separation tags, and none are required: domain separation was removed from the scope of #300 by
  decision of the issue owner. Values of different kinds are separated by position and by preimage length, with one
  exception: an asset leaf `abi.encode(address, uint256)` and a fold node `abi.encode(bytes32, bytes32)` both have
  64-byte preimages. They never occur at the same position of the same structure. What is proven is injectivity of each
  encoding (COM-05), up to keccak256 collisions.
- The commitment has no epoch counter or nonce. Two epochs with an identical committed state have the same commitment,
  and an identical payload is accepted for both. This is benign because the guest is deterministic in the committed
  state. Replay of old public values with a different committed state is rejected (COM-01).
- The vault list is bound by the fold over `vaultsEpoch`, the snapshot taken at the epoch start. The vault count is not
  separately committed, but the fold has length-dependent depth, so a different number of leaves gives a different hash
  up to collisions.
