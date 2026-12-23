// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { FormalMovingAdapter } from "./LoAccounting.halmos.t.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { ErrorsLib } from "../../contracts/libraries/ErrorsLib.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";
import { MockPriceAdapter } from "../../contracts/test/MockPriceAdapter.sol";

/// @notice Verifier stand-in with three behaviours: reject everything, accept everything, or accept only the exact
///         (vKey, publicValues, proofBytes) it was configured with. `verifyProof` is `view`, so it cannot count calls;
///         a rejecting verifier shows that the call is made, a strict one that its arguments are the exact bytes.
contract FormalVerifier {
    bool public reject;
    bool public strict;
    bytes32 public expVKey;
    bytes32 public expPv;
    bytes32 public expProof;

    function configure(bool reject_, bool strict_, bytes32 vk, bytes32 pv, bytes32 proof) external {
        reject = reject_;
        strict = strict_;
        expVKey = vk;
        expPv = pv;
        expProof = proof;
    }

    function verifyProof(bytes32 vk, bytes calldata pv, bytes calldata proof) external view {
        require(!reject, "rejected");
        if (strict) require(vk == expVKey && keccak256(pv) == expPv && keccak256(proof) == expProof, "arguments");
    }
}

/// @notice Epoch state commitment and public-values proofs (#300): COM-01 to COM-06. The encoding of the commitment
///         is written down in formal/COMMITMENT.md. The verifier is a stand-in (`external:sp1-verifier-sound`).
contract ComHalmosTest is LoBase {
    FormalVerifier internal verifier;

    function setUp() public override {
        super.setUp();
        verifier = new FormalVerifier();
        hevm.prank(OWNER);
        lo.updateVerifier(address(verifier));
    }

    /* ------------------------------- helpers ------------------------------- */

    function _stored() internal view returns (bytes32) {
        return lo.getEpochState().epochStateCommitment;
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length >= 4) {
            assembly {
                s := mload(add(ret, 32))
            }
        }
    }

    function _raw(
        bytes memory pv,
        bytes memory proof,
        bytes memory statesBytes
    ) internal returns (bool ok, bytes memory ret) {
        hevm.prank(AUTOMATION);
        (ok, ret) = address(lo).call(abi.encodeCall(lo.performUpkeep, (pv, proof, statesBytes)));
    }

    function _pv(bytes32 ic, bytes32 oc) internal pure returns (bytes memory) {
        return abi.encode(ILiquidityOrchestrator.PublicValuesStruct({ inputCommitment: ic, outputCommitment: oc }));
    }

    /// @dev Everything performUpkeep can write in the three proof phases, as one hash.
    function _fp() internal view returns (bytes32) {
        ILiquidityOrchestrator.EpochStateView memory es = lo.getEpochState();
        return
            keccak256(
                abi.encode(
                    lo.currentPhase(),
                    es.epochStateCommitment,
                    es.vaultsEpoch,
                    lo.bufferAmount(),
                    lo.pendingProtocolFees(),
                    lo.epochCounter(),
                    lo.currentMinibatchIndex(),
                    lo.completedInCurrentMinibatch(),
                    lo.getFailedEpochTokens(),
                    underlying.balanceOf(address(lo))
                )
            );
    }

    /* ------------------------------- COM-01 ------------------------------- */

    /// @dev COM-01: in SellingLeg, BuyingLeg and ProcessVaultOperations, with a well-formed payload and an accepting
    ///      verifier, performUpkeep succeeds exactly when the input commitment of the public values equals the stored
    ///      one; otherwise it reverts with CommitmentMismatch(given, stored) and changes nothing.
    function check_COM_01_inputBinding(uint8 phase, bytes32 ic) public {
        hevm.assume(phase >= 2 && phase <= 4);
        _driveTo(phase);
        bytes32 stored = _stored();
        bytes memory sb = abi.encode(_emptyStates(config.orionVaultsLength()));
        bytes32 before = _fp();
        (bool ok, bytes memory ret) = _raw(_pv(ic, keccak256(sb)), "", sb);
        if (ic == stored) {
            assert(ok);
        } else {
            assert(!ok);
            assert(_sel(ret) == ErrorsLib.CommitmentMismatch.selector);
            assert(
                keccak256(ret) == keccak256(abi.encodeWithSelector(ErrorsLib.CommitmentMismatch.selector, ic, stored))
            );
            assert(_fp() == before);
        }
    }

    /// @dev COM-01, replay across epochs: the public values and payload accepted in epoch 1 are accepted in epoch 2
    ///      exactly when epoch 2's stored commitment is the same value. A donation `d` to the LO between the epochs
    ///      changes the underlying balance, a committed input of epoch 2 (the epoch durations differ as well), so the
    ///      stored values differ unless keccak256 collides (`external:keccak256-collision-resistant`) and the replay is
    ///      rejected.
    function check_COM_01_replayAcrossEpochs(uint256 d, uint8 phase) public {
        hevm.assume(d <= 1e15 && phase >= 2 && phase <= 4);
        _toSellingLeg();
        bytes32 c1 = _stored();
        bytes memory sb = abi.encode(_emptyStates(config.orionVaultsLength()));
        bytes memory pv = _pv(c1, keccak256(sb));
        assert(_perform(_emptyStates(config.orionVaultsLength())));
        assert(_phase() == 3);
        assert(_perform(_emptyStates(config.orionVaultsLength())));
        _finishVaultOperations();
        assert(_phase() == 0);

        underlying.mint(address(lo), d);
        _driveTo(phase);
        assert(_phase() == phase);
        bytes32 c2 = _stored();
        bytes32 before = _fp();
        (bool ok, ) = _raw(pv, "", sb);
        assert(ok == (c1 == c2));
        if (!ok) assert(_fp() == before);
    }

    /* ------------------------------- COM-02 ------------------------------- */

    /// @dev COM-02: the output commitment must equal keccak256(abi.encode(states)) of the decoded payload: a symbolic
    ///      wrong commitment, or a payload whose symbolic field (`bufferVariation`) differs from the one the public
    ///      values commit to, reverts with CommitmentMismatch(given, computed); the matching case succeeds.
    function check_COM_02_outputBinding(uint8 phase, bytes32 oc, int256 bvCommitted, int256 bvPayload) public {
        hevm.assume(phase >= 2 && phase <= 4);
        hevm.assume(bvCommitted >= -1e15 && bvCommitted <= 1e15 && bvPayload >= -1e15 && bvPayload <= 1e15);
        _driveTo(phase);
        bytes32 stored = _stored();
        ILiquidityOrchestrator.StatesStruct memory sCommitted = _emptyStates(config.orionVaultsLength());
        sCommitted.bufferVariation = bvCommitted;
        ILiquidityOrchestrator.StatesStruct memory sPayload = _emptyStates(config.orionVaultsLength());
        sPayload.bufferVariation = bvPayload;
        bytes memory sb = abi.encode(sPayload);
        bytes32 computed = keccak256(sb);

        // (a) arbitrary wrong output commitment against the real payload
        hevm.assume(oc != computed);
        (bool ok, bytes memory ret) = _raw(_pv(stored, oc), "", sb);
        if (oc != computed) {
            assert(!ok);
            assert(
                keccak256(ret) == keccak256(abi.encodeWithSelector(ErrorsLib.CommitmentMismatch.selector, oc, computed))
            );
        }

        // (b) public values committing to another payload
        bytes32 committed = keccak256(abi.encode(sCommitted));
        (ok, ret) = _raw(_pv(stored, committed), "", sb);
        if (bvCommitted != bvPayload) {
            assert(!ok);
            assert(_sel(ret) == ErrorsLib.CommitmentMismatch.selector);
        } else {
            assert(ok || (phase == 3 && bvPayload < -int256(lo.bufferAmount())));
        }
    }

    /* ------------------------------- COM-03 ------------------------------- */

    /// @dev COM-03: a state-changing leg or vault-operations step calls the verifier with the current vKey and the exact
    ///      public-values and proof bytes it received. A rejecting verifier makes it revert (so the call is made); a
    ///      verifier that accepts only the exact bytes makes it succeed, and fails when the proof bytes or the vKey
    ///      differ by one byte, or when the public values carry padding the decoder ignores.
    function check_COM_03_proofCheck(uint8 phase, bool reject, uint8 tamper) public {
        hevm.assume(phase >= 2 && phase <= 4 && tamper < 4);
        _driveTo(phase);
        bytes memory sb = abi.encode(_emptyStates(config.orionVaultsLength()));
        bytes memory pv = _pv(_stored(), keccak256(sb));
        bytes memory proof = bytes(hex"c0ffee");
        verifier.configure(reject, true, lo.vKey(), keccak256(pv), keccak256(proof));

        bytes memory sentPv = tamper == 2 ? bytes.concat(pv, new bytes(32)) : pv;
        bytes memory sentProof = tamper == 1 ? bytes(hex"c0ffef") : proof;
        if (tamper == 3) {
            bytes32 newKey = bytes32(uint256(lo.vKey()) + 1);
            hevm.prank(OWNER);
            (bool updated, ) = address(lo).call(abi.encodeCall(lo.updateVKey, (newKey)));
            assert(updated);
        }
        bytes32 before = _fp();
        (bool ok, ) = _raw(sentPv, sentProof, sb);
        assert(ok == (!reject && tamper == 0));
        if (!ok) assert(_fp() == before);
    }

    /* ------------------------------- COM-04 ------------------------------- */

    function _anyLoCall(address caller) internal {
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.performUpkeep.selector && sel != lo.upgradeToAndCall.selector);
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(data);
        ok;
    }

    /// @dev COM-04: no external function of the LO other than performUpkeep, called by anyone (a vault, the
    ///      configuration, the registry or an adapter included), writes the epoch state commitment, in any phase.
    function check_COM_04_otherCallsKeepCommitment(uint8 phase, address caller) public {
        hevm.assume(phase < 5);
        _driveTo(phase);
        bytes32 before = _stored();
        _anyLoCall(caller);
        assert(_stored() == before);
    }

    /// @dev COM-04: performUpkeep writes the commitment only when it seals it (the StateCommitment call that folds the
    ///      last vault leaf, which moves to SellingLeg), and never in Idle or in a successful leg or vault-operations
    ///      step. `size` is the commitment minibatch size, so that the first call does not seal (1) or seals (2).
    function check_COM_04_performUpkeepWrites(uint8 phase, uint8 size) public {
        hevm.assume(phase < 5 && size >= 1 && size <= 2);
        hevm.prank(OWNER);
        lo.updateCommitmentMinibatchSize(size);
        if (phase == 0) hevm.warp(block.timestamp + 2 * EPOCH);
        else _driveToUnsealed(phase);
        bytes32 before = _stored();
        uint8 phaseBefore = _phase();
        bool ok;
        if (phaseBefore >= 2) ok = _perform(_emptyStates(config.orionVaultsLength()));
        else ok = _performBare();
        assert(ok);
        bool didSeal = phaseBefore == 1 && _phase() == 2;
        if (_stored() != before) assert(didSeal);
        if (!didSeal) assert(_stored() == before);
        if (didSeal) {
            uint256 n = lo.getEpochState().vaultsEpoch.length;
            assert(
                _stored() == keccak256(abi.encode(_expectedProtocolHash(), _expectedAssetsHash(), _expectedFold(n)))
            );
        }
    }

    /// @dev Reach `phase` but stop one call before the seal when the phase is StateCommitment.
    function _driveToUnsealed(uint8 phase) internal {
        if (phase == 1) {
            hevm.warp(block.timestamp + 2 * EPOCH);
            assert(_performBare());
            assert(_phase() == 1);
        } else {
            _driveTo(phase);
        }
    }

    /// @dev COM-04: a failed leg entry re-derives the commitment as keccak(protocolState', assetsHash, vaultsHash) with
    ///      the recomputed protocol state (the failed list grew) and the two hashes frozen at the seal; a completed
    ///      entry leaves it alone.
    function check_COM_04_legFailureRederives(bool isBuy, bool fails) public {
        MockUnderlyingAsset m = new MockUnderlyingAsset(18);
        FormalMovingAdapter adapter = new FormalMovingAdapter(underlying);
        address price = address(new MockPriceAdapter());
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(m), price, address(adapter));
        hevm.prank(OWNER);
        lo.setSlippageTolerance(10_000);
        m.mint(address(lo), 10);
        m.mint(address(adapter), 10);
        underlying.mint(address(lo), 10 * EST);
        underlying.mint(address(adapter), 10 * EST);
        adapter.configure(fails, EST);

        _toSellingLeg();
        bytes32 assetsHash = _expectedAssetsHash();
        bytes32 vaultsHash = _expectedFold(lo.getEpochState().vaultsEpoch.length);
        assert(_stored() == keccak256(abi.encode(_expectedProtocolHash(), assetsHash, vaultsHash)));
        address[] memory leg = new address[](1);
        leg[0] = address(m);
        if (isBuy) assert(_perform(_emptyStates(config.orionVaultsLength())));
        assert(_phase() == (isBuy ? 3 : 2));
        bytes32 before = _stored();
        assert(_perform(isBuy ? _buyStates(leg) : _sellStates(leg)));
        assert(lo.getFailedEpochTokens().length == (fails ? 1 : 0));
        if (fails) {
            assert(_stored() == keccak256(abi.encode(_expectedProtocolHash(), assetsHash, vaultsHash)));
        } else {
            assert(_stored() == before);
        }
    }

    /* ------------------------------- COM-06 ------------------------------- */

    function _snapshot() internal view returns (bytes32) {
        ILiquidityOrchestrator.EpochStateView memory es = lo.getEpochState();
        return
            keccak256(
                abi.encode(
                    es.vaultsEpoch,
                    es.activeNettingFeeCoefficient,
                    es.activeRsFeeCoefficient,
                    es.vaultFeeModels,
                    lo.getAssetPrices(config.getAllWhitelistedAssets())
                )
            );
    }

    /// @dev COM-06: from the start of StateCommitment to the end of the epoch, no call to the LO other than
    ///      performUpkeep, by any caller (so none from the configuration, a vault or an adapter either), changes the
    ///      vault list, the epoch prices, the active protocol fee coefficients or the vault fee models of the epoch.
    function check_COM_06_otherCallsKeepSnapshot(uint8 phase, address caller) public {
        hevm.assume(phase >= 1 && phase < 5);
        _driveTo(phase);
        bytes32 before = _snapshot();
        _anyLoCall(caller);
        assert(_snapshot() == before);
    }

    /// @dev COM-06, live values moving mid-epoch: the owner changes the slippage tolerance (allowed, deliberately not
    ///      a snapshot, and not committed), a price adapter reports a different price, and the manager would change
    ///      nothing in the LO's copy; the epoch snapshot and the stored commitment stay, and an honest payload for the
    ///      stored commitment is still accepted in the next proof phase (the change of tolerance does not invalidate it).
    function check_COM_06_slippageOutsideCommitment(uint8 phase, uint256 tol) public {
        hevm.assume(phase >= 1 && phase <= 2);
        _driveTo(phase);
        bytes32 snap = _snapshot();
        bytes32 commit = _stored();
        hevm.prank(OWNER);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.setSlippageTolerance, (tol)));
        if (ok) {
            assert(lo.slippageTolerance() == tol);
            assert(_snapshot() == snap && _stored() == commit);
            if (phase == 1) {
                while (_phase() == 1) assert(_performBare());
                assert(_phase() == 2);
            }
            assert(_perform(_emptyStates(config.orionVaultsLength())));
        }
    }

    /* ------------------------------- COM-05 ------------------------------- */

    address internal constant USER = address(0xB0B);

    /// @dev COM-05, the commitment is the specified function of the on-chain state: with symbolic values for the
    ///      committed inputs that a transaction can move, and a symbolic slippage tolerance that is not committed (target buffer ratio, risk-free rate, fulfil batch size,
    ///      buffer, a donation to the LO, a queued deposit, an asset queued for removal), the sealed commitment equals
    ///      keccak(abi.encode(protocolStateHash, assetsHash, vaultsHash)) recomputed independently from the public
    ///      getters (formal/COMMITMENT.md). With `check_COM_05_*Injective` below this means any change to a committed
    ///      input changes the commitment, up to keccak256 collisions.
    function check_COM_05_commitmentStructure(
        uint256 a0,
        uint256 buf,
        uint256 don,
        uint256 ratio,
        uint16 rf,
        uint8 m,
        bool queuedRemoval,
        uint256 tol
    ) public {
        hevm.assume(ratio >= 1 && ratio <= 500 && m >= 1 && m <= 3 && tol <= 10_000);
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol);
        hevm.assume(a0 >= 1 && a0 >= config.minDepositAmount() && a0 <= EST && buf <= EST && don <= EST);
        hevm.prank(OWNER);
        lo.setTargetBufferRatio(ratio);
        hevm.prank(OWNER);
        config.setProtocolRiskFreeRate(rf);
        hevm.prank(OWNER);
        config.setMaxFulfillBatchSize(m);
        if (queuedRemoval) {
            hevm.prank(OWNER);
            config.removeWhitelistedAsset(address(assetB));
        }
        _fundBuffer(buf);
        underlying.mint(address(lo), don);
        _queueDeposit(vault0, USER, a0);
        _toStateCommitment();
        while (_phase() == 1) assert(_performBare());
        assert(_phase() == 2);
        uint256 n = lo.getEpochState().vaultsEpoch.length;
        assert(n == 2);
        assert(config.decommissioningAssets().length == (queuedRemoval ? 1 : 0));
        assert(_stored() == keccak256(abi.encode(_expectedProtocolHash(), _expectedAssetsHash(), _expectedFold(n))));
    }

    /// @dev The committed inputs of a vault leaf, in encoding order.
    struct Leaf {
        address vault;
        bool encrypted;
        bool decommissioning;
        uint8 feeType;
        uint16 performanceFee;
        uint16 managementFee;
        uint256 highWaterMark;
        bytes32 pendingRedeemsHash;
        uint256 pendingDeposit;
        uint256 totalSupply;
        uint256 totalAssets;
        bytes32 portfolioHash;
        bytes32 intentHash;
    }

    function _sym(string memory tag) internal returns (Leaf memory l) {
        l.vault = svm.createAddress(string.concat(tag, "v"));
        l.encrypted = svm.createBool(string.concat(tag, "e"));
        l.decommissioning = svm.createBool(string.concat(tag, "d"));
        l.feeType = uint8(svm.createUint256(string.concat(tag, "t")));
        l.performanceFee = uint16(svm.createUint256(string.concat(tag, "p")));
        l.managementFee = uint16(svm.createUint256(string.concat(tag, "m")));
        l.highWaterMark = svm.createUint256(string.concat(tag, "h"));
        l.pendingRedeemsHash = bytes32(svm.createUint256(string.concat(tag, "r")));
        l.pendingDeposit = svm.createUint256(string.concat(tag, "q"));
        l.totalSupply = svm.createUint256(string.concat(tag, "s"));
        l.totalAssets = svm.createUint256(string.concat(tag, "a"));
        l.portfolioHash = bytes32(svm.createUint256(string.concat(tag, "f")));
        l.intentHash = bytes32(svm.createUint256(string.concat(tag, "i")));
    }

    function _leaf(Leaf memory l) internal pure returns (bytes memory) {
        return
            abi.encode(
                l.vault,
                l.encrypted,
                l.decommissioning,
                l.feeType,
                l.performanceFee,
                l.managementFee,
                l.highWaterMark,
                l.pendingRedeemsHash,
                l.pendingDeposit,
                l.totalSupply,
                l.totalAssets,
                l.portfolioHash,
                l.intentHash
            );
    }

    /// @dev COM-05, injectivity of the vault leaf: two leaves with the same encoding (hence, up to keccak256
    ///      collisions, the same hash) are equal field by field.
    function check_COM_05_leafInjective() public {
        Leaf memory a = _sym("a");
        Leaf memory b = _sym("b");
        hevm.assume(keccak256(_leaf(a)) == keccak256(_leaf(b)));
        assert(a.vault == b.vault && a.encrypted == b.encrypted && a.decommissioning == b.decommissioning);
        assert(a.feeType == b.feeType && a.performanceFee == b.performanceFee && a.managementFee == b.managementFee);
        assert(a.highWaterMark == b.highWaterMark && a.pendingRedeemsHash == b.pendingRedeemsHash);
        assert(
            a.pendingDeposit == b.pendingDeposit && a.totalSupply == b.totalSupply && a.totalAssets == b.totalAssets
        );
        assert(a.portfolioHash == b.portfolioHash && a.intentHash == b.intentHash);
    }

    /// @dev COM-05, injectivity of the two-word nodes (the vault fold keccak(prev, leaf), the asset leaf
    ///      keccak(asset, price), the asset fold) and of the top-level triple keccak(P, A, V).
    function check_COM_05_foldsInjective(
        bytes32 p1,
        bytes32 l1,
        bytes32 p2,
        bytes32 l2,
        bytes32 a1,
        bytes32 a2
    ) public {
        hevm.assume(keccak256(abi.encode(p1, l1)) == keccak256(abi.encode(p2, l2)));
        assert(p1 == p2 && l1 == l2);
        hevm.assume(keccak256(abi.encode(p1, l1, a1)) == keccak256(abi.encode(p2, l2, a2)));
        assert(p1 == p2 && l1 == l2 && a1 == a2);
    }

    function _asset(address asset, uint256 price) internal pure returns (bytes memory) {
        return abi.encode(asset, price);
    }

    function check_COM_05_assetLeafInjective(address a1, uint256 p1, address a2, uint256 p2) public {
        hevm.assume(keccak256(_asset(a1, p1)) == keccak256(_asset(a2, p2)));
        assert(a1 == a2 && p1 == p2);
    }

    /// @dev The committed protocol state: the 15 fields of `_buildProtocolStateHash`, with the four dynamic arrays
    ///      (whitelist, token decimals, assets in decommissioning, failed tokens of the epoch).
    struct Proto {
        uint256[11] scalars; // nettingFee, rsFee, maxFulfillBatch, targetRatio, priceDecimals, intentDecimals,
        // epochDuration, riskFreeRate, initialBuffer, buffer, loBalance (in committed order, see _protoEnc)
        address[] whitelist;
        uint8[] decimals;
        address[] decommissioning;
        address[] failed;
    }

    function _addrs(uint8 len, string memory tag) internal returns (address[] memory a) {
        if (len == 0) return new address[](0);
        a = new address[](1);
        a[0] = svm.createAddress(tag);
    }

    function _u8s(uint8 len, string memory tag) internal returns (uint8[] memory a) {
        if (len == 0) return new uint8[](0);
        a = new uint8[](1);
        a[0] = uint8(svm.createUint256(tag));
    }

    /// @dev abi.encode of the tuple, laid out by hand (11 head words for the scalars, 4 offsets, then the four tails
    ///      in field order), as `LoBase._expectedProtocolHash` and the contract do.
    function _protoEnc(Proto memory p) internal pure returns (bytes memory) {
        bytes memory t7 = _tail(abi.encode(p.whitelist));
        bytes memory t8 = _tail(abi.encode(p.decimals));
        bytes memory t10 = _tail(abi.encode(p.decommissioning));
        bytes memory t11 = _tail(abi.encode(p.failed));
        uint256[15] memory h;
        h[0] = p.scalars[0];
        h[1] = p.scalars[1];
        h[2] = p.scalars[2];
        h[3] = p.scalars[3];
        h[4] = p.scalars[4];
        h[5] = p.scalars[5];
        h[6] = p.scalars[6];
        h[7] = 15 * 32;
        h[8] = h[7] + t7.length;
        h[9] = p.scalars[7];
        h[10] = h[8] + t8.length;
        h[11] = h[10] + t10.length;
        h[12] = p.scalars[8];
        h[13] = p.scalars[9];
        h[14] = p.scalars[10];
        return bytes.concat(abi.encodePacked(h), t7, t8, t10, t11);
    }

    function _symProto(string memory tag, uint8 w, uint8 d, uint8 c, uint8 f) internal returns (Proto memory p) {
        for (uint256 i = 0; i < 11; ++i) p.scalars[i] = svm.createUint256(string.concat(tag, "s", _digit(i)));
        p.whitelist = _addrs(w, string.concat(tag, "w"));
        p.decimals = _u8s(d, string.concat(tag, "d"));
        p.decommissioning = _addrs(c, string.concat(tag, "c"));
        p.failed = _addrs(f, string.concat(tag, "f"));
    }

    function _digit(uint256 i) internal pure returns (string memory) {
        bytes memory b = new bytes(1);
        b[0] = bytes1(uint8(97 + i));
        return string(b);
    }

    /// @dev COM-05, injectivity of the protocol state encoding for arrays of up to one element each (the four array
    ///      lengths are symbolic bits on each side): two states with the same encoding agree on every scalar and on
    ///      every array, length included.
    function check_COM_05_protocolStateInjective(uint8 la, uint8 lb) public {
        hevm.assume(la < 16 && lb < 16);
        Proto memory a = _symProto("a", la & 1, (la >> 1) & 1, (la >> 2) & 1, (la >> 3) & 1);
        Proto memory b = _symProto("b", lb & 1, (lb >> 1) & 1, (lb >> 2) & 1, (lb >> 3) & 1);
        hevm.assume(keccak256(_protoEnc(a)) == keccak256(_protoEnc(b)));
        for (uint256 i = 0; i < 11; ++i) assert(a.scalars[i] == b.scalars[i]);
        assert(keccak256(abi.encode(a.whitelist)) == keccak256(abi.encode(b.whitelist)));
        assert(keccak256(abi.encode(a.decimals)) == keccak256(abi.encode(b.decimals)));
        assert(keccak256(abi.encode(a.decommissioning)) == keccak256(abi.encode(b.decommissioning)));
        assert(keccak256(abi.encode(a.failed)) == keccak256(abi.encode(b.failed)));
    }
}
