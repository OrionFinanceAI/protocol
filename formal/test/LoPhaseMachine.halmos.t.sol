// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { IExecutionAdapter } from "../../contracts/interfaces/IExecutionAdapter.sol";
import { LiquidityOrchestrator } from "../../contracts/LiquidityOrchestrator.sol";

/// @notice Phase-machine proofs for the LiquidityOrchestrator (#297). Phase numbering: 0 Idle, 1 StateCommitment,
///         2 SellingLeg, 3 BuyingLeg, 4 ProcessVaultOperations. Every test starts from a state reached through real
///         calls, never from a forged storage value. Bounds: 2 vaults, 3 assets (underlying, B, C), legs of at most 2
///         entries, minibatch sizes 1..2.
contract LoPhaseMachineHalmosTest is LoBase {
    /* ------------------------------------------------------------------------ */
    /*                                  gating                                  */
    /* ------------------------------------------------------------------------ */

    /// @dev LO-04: performUpkeep reverts for every caller other than owner() / automationRegistry, and for every
    ///      caller while paused, in every phase.
    function check_LO_04_performUpkeep_gating(uint8 phase, address caller, bool paused) public {
        hevm.assume(phase < 5);
        _driveTo(phase);
        if (paused) {
            hevm.prank(OWNER);
            lo.pause();
        }

        bool authorized = caller == OWNER || caller == AUTOMATION;
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.performUpkeep, ("", "", "")));

        if (!authorized || paused) assert(!ok);
    }

    /// @dev Non-vacuity control for LO-04: the registry can start an epoch when due and unpaused.
    function check_LO_04_control_registrySucceeds() public {
        hevm.warp(block.timestamp + 2 * EPOCH);
        hevm.prank(AUTOMATION);
        lo.performUpkeep("", "", "");
        assert(_phase() == 1);
    }

    /// @dev LO-02: only owner() can unpause (the guardian cannot); LO-01 is in Probe.halmos.t.sol.
    function check_LO_02_unpause_onlyOwner(address caller) public {
        hevm.prank(OWNER);
        lo.pause();
        hevm.assume(caller != OWNER);
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.unpause, ()));
        assert(!ok);
        assert(lo.paused());
    }

    /// @dev LO-05: callbacks are gated. A caller that is not a registered vault cannot pull funds; `withdraw` is for
    ///      decommissioned vaults only (none exist here); the self-call entrypoints are for the LO itself;
    ///      setExecutionAdapter is for OrionConfig only.
    function check_LO_05_callbackGating(address caller, address user, uint256 amount, address asset) public {
        hevm.assume(caller != address(vault0) && caller != address(vault1) && caller != address(lo));
        hevm.assume(caller != address(config));

        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.returnDepositFunds, (user, amount)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo.transferVaultFees, (amount)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo.transferRedemptionFunds, (user, amount)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo.withdraw, (amount, user)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo._executeSell, (asset, amount, amount)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo._executeBuy, (asset, amount, amount)));
        assert(!ok);
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo.setExecutionAdapter, (asset, IExecutionAdapter(address(0)))));
        assert(!ok);

        // A registered vault is not enough for `withdraw` (decommissioned only).
        hevm.prank(address(vault0));
        (ok, ) = address(lo).call(abi.encodeCall(lo.withdraw, (amount, user)));
        assert(!ok);
    }

    /// @dev LO-03: the owner-only LO entrypoints revert for every other caller (updateEpochDuration also admits the
    ///      guardian, which the OrionConfig default makes address(0) here and is excluded by the assumption).
    function check_LO_03_ownerOnlyEntrypoints(address caller, uint256 x, address a, bytes32 k) public {
        hevm.assume(caller != OWNER);
        bytes[9] memory calls = [
            abi.encodeCall(lo.updateExecutionMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.updateMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.updateCommitmentMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.updateAutomationRegistry, (a)),
            abi.encodeCall(lo.updateVerifier, (a)),
            abi.encodeCall(lo.updateVKey, (k)),
            abi.encodeCall(lo.setTargetBufferRatio, (x)),
            abi.encodeCall(lo.setSlippageTolerance, (x)),
            abi.encodeCall(lo.claimProtocolFees, (x))
        ];
        for (uint256 i = 0; i < calls.length; ++i) {
            hevm.prank(caller);
            (bool ok, ) = address(lo).call(calls[i]);
            assert(!ok);
        }
        hevm.prank(caller);
        (bool ok2, ) = address(lo).call(abi.encodeCall(lo.withdrawLiquidity, (x)));
        assert(!ok2);
        hevm.assume(caller != config.guardian());
        hevm.prank(caller);
        (ok2, ) = address(lo).call(abi.encodeCall(lo.updateEpochDuration, (uint32(x))));
        assert(!ok2);
    }

    /// @dev LO-03 (second half): the owner is refused zero values and zero addresses where the code says so, and
    ///      out-of-range ratios and tolerances.
    function check_LO_03_zeroAndRangeRejected(uint256 big) public {
        hevm.assume(big > 10_000);
        bytes[11] memory calls = [
            abi.encodeCall(lo.updateExecutionMinibatchSize, (uint8(0))),
            abi.encodeCall(lo.updateMinibatchSize, (uint8(0))),
            abi.encodeCall(lo.updateCommitmentMinibatchSize, (uint8(0))),
            abi.encodeCall(lo.updateAutomationRegistry, (address(0))),
            abi.encodeCall(lo.updateVerifier, (address(0))),
            abi.encodeCall(lo.updateVKey, (bytes32(0))),
            abi.encodeCall(lo.setTargetBufferRatio, (uint256(0))),
            abi.encodeCall(lo.setTargetBufferRatio, (big)),
            abi.encodeCall(lo.setSlippageTolerance, (big)),
            abi.encodeCall(lo.updateEpochDuration, (uint32(0))),
            abi.encodeCall(lo.claimProtocolFees, (uint256(0)))
        ];
        for (uint256 i = 0; i < calls.length; ++i) {
            hevm.prank(OWNER);
            (bool ok, ) = address(lo).call(calls[i]);
            assert(!ok);
        }
    }

    /* ------------------------------------------------------------------------ */
    /*                       state writes and non-Idle freeze                    */
    /* ------------------------------------------------------------------------ */

    /// @dev LO-07 + LO-17 (first half): for an arbitrary call to the LO from an arbitrary caller, in every phase,
    ///      currentPhase changes only if the selector is performUpkeep; bufferAmount and pendingProtocolFees change
    ///      only through depositLiquidity, withdrawLiquidity, claimProtocolFees or performUpkeep. upgradeToAndCall is
    ///      excluded (UPG-02 owns upgrades: a new implementation can write anything).
    function check_LO_07_phaseWrittenOnlyByPerformUpkeep(uint8 phase, address caller) public {
        hevm.assume(phase < 5);
        _driveTo(phase);

        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.performUpkeep.selector && sel != lo.upgradeToAndCall.selector);

        uint8 phaseBefore = _phase();
        uint256 bufferBefore = lo.bufferAmount();
        uint256 feesBefore = lo.pendingProtocolFees();
        uint256 epochBefore = lo.epochCounter();

        hevm.prank(caller);
        (bool ok, ) = address(lo).call(data);
        ok;

        assert(_phase() == phaseBefore);
        assert(lo.epochCounter() == epochBefore); // LO-10: only the last performUpkeep of an epoch moves it
        if (
            sel != lo.depositLiquidity.selector &&
            sel != lo.withdrawLiquidity.selector &&
            sel != lo.claimProtocolFees.selector
        ) {
            assert(lo.bufferAmount() == bufferBefore);
            assert(lo.pendingProtocolFees() == feesBefore);
        }
    }

    /// @dev LO-09: while the phase is not Idle the listed admin setters revert (depositLiquidity is LO-23). setSlippageTolerance is deliberately
    ///      not in the list (#309) and the control below shows it still works.
    function check_LO_09_adminSettersFrozenWhenNotIdle(uint8 phase, uint256 x, uint256 amount) public {
        hevm.assume(phase >= 1 && phase < 5);
        _driveTo(phase);

        bytes[6] memory calls = [
            abi.encodeCall(lo.withdrawLiquidity, (amount)),
            abi.encodeCall(lo.updateEpochDuration, (uint32(x))),
            abi.encodeCall(lo.updateExecutionMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.updateMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.updateCommitmentMinibatchSize, (uint8(x))),
            abi.encodeCall(lo.setTargetBufferRatio, (x))
        ];
        for (uint256 i = 0; i < calls.length; ++i) {
            hevm.prank(OWNER);
            (bool ok, ) = address(lo).call(calls[i]);
            assert(!ok);
        }

        hevm.assume(x <= 10_000);
        hevm.prank(OWNER);
        lo.setSlippageTolerance(x);
        assert(lo.slippageTolerance() == x);
    }

    /// @dev Non-vacuity control for LO-09: from Idle the same setters accept valid values.
    function check_LO_09_control_idleAllows() public {
        hevm.startPrank(OWNER);
        lo.updateExecutionMinibatchSize(2);
        lo.updateMinibatchSize(2);
        lo.updateCommitmentMinibatchSize(2);
        lo.setTargetBufferRatio(100);
        lo.updateEpochDuration(2 days);
        hevm.stopPrank();
        assert(lo.executionMinibatchSize() == 2 && lo.minibatchSize() == 2 && lo.commitmentMinibatchSize() == 2);
    }

    /* ------------------------------------------------------------------------ */
    /*                          Idle, commitment, vault ops                      */
    /* ------------------------------------------------------------------------ */

    /// @dev LO-06 (Idle), LO-08, LO-10: from Idle with a symbolic timestamp, performUpkeep stays Idle with no counter
    ///      change when not due, and moves to StateCommitment (registry non-empty) exactly when checkUpkeep() said so.
    function check_LO_08_idleStartsIffDue(uint256 t) public {
        hevm.assume(t >= block.timestamp && t < type(uint64).max);
        hevm.warp(t);
        bool due = lo.checkUpkeep();
        uint256 epochBefore = lo.epochCounter();

        bool ok = _performBare();

        assert(ok);
        assert(lo.epochCounter() == epochBefore);
        assert(_phase() == (due ? 1 : 0));
    }

    /// @dev LO-11 + LO-19: during StateCommitment each call folds `commitmentMinibatchSize` leaves; the phase leaves
    ///      StateCommitment exactly after ceil(N / size) calls and not before, for size in 1..2.
    function check_LO_19_commitmentLiveness(uint8 size) public {
        hevm.assume(size >= 1 && size <= 2);
        hevm.prank(OWNER);
        lo.updateCommitmentMinibatchSize(size);
        _toStateCommitment();

        uint256 n = config.orionVaultsLength();
        uint256 calls = (n + size - 1) / size;
        uint256 epochBefore = lo.epochCounter();
        for (uint256 i = 0; i < calls; ++i) {
            assert(_phase() == 1);
            assert(_performBare());
            assert(lo.epochCounter() == epochBefore);
        }
        assert(_phase() == 2);
        assert(lo.getEpochState().epochStateCommitment != bytes32(0));
    }

    /// @dev LO-06 (ProcessVaultOperations), LO-10, LO-13, LO-18, LO-20: vault windows of size s are processed in
    ///      order; the phase leaves ProcessVaultOperations exactly after ceil(N / s) calls, epochCounter grows by one
    ///      only on that last call, and the next update time is `now + epochDuration`.
    function check_LO_13_vaultOperationsWindows(uint8 size) public {
        hevm.assume(size >= 1 && size <= 2);
        if (size == 1) _vaultWindows(1);
        else _vaultWindows(2);
    }

    function _vaultWindows(uint8 size) internal {
        // concrete, distinct totals: symbolic ones push the fee/high-water-mark arithmetic into the solver
        uint256 total0 = 1_000_000;
        uint256 total1 = 2_000_000;
        hevm.prank(OWNER);
        lo.updateMinibatchSize(size);
        _toProcessVaultOperations();

        uint256 n = config.orionVaultsLength();
        uint256 calls = (n + size - 1) / size;
        uint256 epochBefore = lo.epochCounter();

        ILiquidityOrchestrator.StatesStruct memory s = _emptyStates(n);
        s.vaults[0].finalTotalAssets = total0;
        s.vaults[1].finalTotalAssets = total1;

        for (uint256 i = 0; i < calls; ++i) {
            assert(_phase() == 4);
            assert(lo.epochCounter() == epochBefore);
            assert(_perform(s));
            // windows in order: with size 1 the first call has processed vault 0 only
            if (size == 1 && i == 0) {
                assert(vault0.totalAssets() == total0);
                assert(vault1.totalAssets() == 0);
            }
        }
        assert(_phase() == 0);
        assert(lo.epochCounter() == epochBefore + 1);
        assert(lo.getFailedEpochTokens().length == 0);
        assert(lo.currentMinibatchIndex() == 0 && lo.completedInCurrentMinibatch() == 0);
        // Every vault was processed exactly once and in order: its recorded total assets is the committed one.
        assert(vault0.totalAssets() == total0);
        assert(vault1.totalAssets() == total1);
        // next update time = now + epochDuration
        hevm.warp(block.timestamp + lo.epochDuration());
        assert(!lo.checkUpkeep());
        hevm.warp(block.timestamp + 1);
        assert(lo.checkUpkeep());
    }

    /* ------------------------------------------------------------------------ */
    /*                                   legs                                    */
    /* ------------------------------------------------------------------------ */

    struct Snap {
        uint8 phase;
        uint16 idx;
        uint16 done;
        uint256 failed;
        uint256 epoch;
    }

    function _snap() internal view returns (Snap memory s) {
        s.phase = _phase();
        s.idx = lo.currentMinibatchIndex();
        s.done = lo.completedInCurrentMinibatch();
        s.failed = lo.getFailedEpochTokens().length;
        s.epoch = lo.epochCounter();
    }

    /// @dev Invariants of one leg call from an in-leg state (LO-06, LO-10, LO-12, LO-14, LO-15).
    function _assertLegStep(Snap memory b, Snap memory a, uint256 legLen, uint8 batch) internal view {
        // phase machine: stay in the leg, or advance to the next phase (b.phase is 2 or 3)
        assert(a.phase == b.phase || a.phase == b.phase + 1);
        assert(a.epoch == b.epoch);
        // at most one failure per call
        assert(a.failed == b.failed || a.failed == b.failed + 1);

        if (a.phase != b.phase) {
            // leg finished: cursors reset, no failure in the finishing call
            assert(a.idx == 0 && a.done == 0);
            assert(a.failed == b.failed);
        } else if (a.failed == b.failed + 1) {
            // failure: the window index does not advance, the cursor never moves backwards
            assert(a.idx == b.idx);
            assert(a.done >= b.done);
        } else {
            // success inside the leg: strictly forward (lexicographic) and in bounds
            assert(a.idx > b.idx || (a.idx == b.idx && a.done > b.done));
            assert(uint256(a.idx) * batch + a.done <= legLen);
        }
        // LO-15: no approval survives any call, whatever the adapter did
        _assertApprovalsCleared();
    }

    function _assertApprovalsCleared() internal view {
        address adapterB = address(lo.executionAdapterOf(address(assetB)));
        assert(underlying.allowance(address(lo), address(hostile)) == 0);
        assert(assetB.allowance(address(lo), address(hostile)) == 0);
        assert(assetC.allowance(address(lo), address(hostile)) == 0);
        assert(underlying.allowance(address(lo), adapterB) == 0);
        assert(assetB.allowance(address(lo), adapterB) == 0);
        assert(assetC.allowance(address(lo), adapterB) == 0);
    }

    /// @dev LO-06 / LO-10 / LO-12 / LO-14 / LO-15 for one sell or buy call: symbolic leg shape (0..2 entries from
    ///      {underlying, B, C}), symbolic adapter outcome (revert or any reported amount), symbolic slippage
    ///      tolerance, minibatch size 1..2.
    function check_LO_12_legStep(uint8 isBuy, uint8 batch, uint8 n, uint8 t0, uint8 t1, uint256 tol) public {
        hevm.assume(isBuy < 2 && batch >= 1 && batch <= 2 && n <= 2 && t0 < 4 && t1 < 4 && tol <= 10_000);
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(batch);
        if (isBuy == 1) _toBuyingLeg();
        else _toSellingLeg();
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol); // allowed in any phase (#309)
        _symbolicAdapter("a");

        // Concrete leg lengths (a symbolic array length cannot be ABI-encoded); n is dispatched literally.
        if (n == 0) _legCall(isBuy == 1, 0, batch, t0, t1);
        else if (n == 1) _legCall(isBuy == 1, 1, batch, t0, t1);
        else _legCall(isBuy == 1, 2, batch, t0, t1);
    }

    function _legCall(bool isBuy, uint256 n, uint8 batch, uint8 t0, uint8 t1) internal {
        address[] memory tokens = new address[](n);
        if (n > 0) tokens[0] = _token(t0);
        if (n > 1) tokens[1] = _token(t1);
        ILiquidityOrchestrator.StatesStruct memory s = isBuy ? _buyStates(tokens) : _sellStates(tokens);
        s.bufferVariation = 0;
        // selector 3 is "assetC with amount 0"
        bool hostileMayRun;
        if (n > 0 && t0 == 3) s = _zeroAmount(s, isBuy, 0);
        else if (n > 0 && t0 == 2) hostileMayRun = true;
        if (n > 1 && t1 == 3) s = _zeroAmount(s, isBuy, 1);
        else if (n > 1 && t1 == 2) hostileMayRun = true;

        Snap memory b = _snap();
        uint256 callsBefore = hostile.calls();
        bool ok = _perform(s);
        if (!ok) return; // reverting calls change nothing; liveness of the leg is LO-21
        _assertLegStep(b, _snap(), n, batch);
        // entries with amount 0 or the underlying never reach an adapter
        if (!hostileMayRun) assert(hostile.calls() == callsBefore);
    }

    function _zeroAmount(
        ILiquidityOrchestrator.StatesStruct memory s,
        bool isBuy,
        uint256 i
    ) internal pure returns (ILiquidityOrchestrator.StatesStruct memory) {
        if (isBuy) s.buyLeg.buyingAmounts[i] = 0;
        else s.sellLeg.sellingAmounts[i] = 0;
        return s;
    }

    /// @dev LO-16: while the hostile adapter runs it calls back into the LO with arbitrary calldata (the adapter is
    ///      not an authorised caller, so only permissionless entrypoints are reachable). The leg-step properties
    ///      still hold, and the phase is never written by the callback.
    function check_LO_16_reentrantAdapter(uint8 isBuy, uint8 batch) public {
        hevm.assume(isBuy < 2 && batch >= 1 && batch <= 2);
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(batch);
        if (isBuy == 1) _toBuyingLeg();
        else _toSellingLeg();
        hostile.configure(false, EST);

        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        hevm.assume(bytes4(data) != lo.upgradeToAndCall.selector);
        hostile.setReentry(address(lo), data);

        address[] memory tokens = new address[](1);
        tokens[0] = address(assetC);
        ILiquidityOrchestrator.StatesStruct memory s = isBuy == 1 ? _buyStates(tokens) : _sellStates(tokens);

        Snap memory b = _snap();
        if (!_perform(s)) return;
        _assertLegStep(b, _snap(), 1, batch);
    }

    /// @dev LO-21 + LO-12 + LO-18 + LO-10: a whole epoch with a symbolic hostile adapter. Legs sell [C, B] and buy
    ///      [C, B]; before every call the adapter's behaviour is re-drawn. After each failure the proven program
    ///      re-proves the legs without the failed token (`external:sp1-guest-skips-failed-tokens`). Every leg
    ///      finishes within L + |failed| calls, and the epoch returns to Idle with the failed list cleared and the
    ///      counter increased by exactly one.
    function check_LO_21_epochCompletesDespiteFailures(uint8 batch, uint256 tol) public {
        hevm.assume(batch >= 1 && batch <= 2 && tol <= 10_000);
        if (batch == 1) _epochWithFailures(1, tol);
        else _epochWithFailures(2, tol);
    }

    function _epochWithFailures(uint8 batch, uint256 tol) internal {
        _fundBuffer(10 * EST); // assumes the buffer absorbs the realised slippage (see LO-23)
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(batch);
        _toSellingLeg();
        uint256 epochBefore = lo.epochCounter();

        address[] memory legTokens = new address[](2);
        legTokens[0] = address(assetC);
        legTokens[1] = address(assetB);

        // sell leg: at most L + |failed| = 2 + 1 calls (only C can fail, B is the honest mock)
        _runLeg(false, legTokens, tol);
        assert(_phase() == 3);
        _runLeg(true, legTokens, tol);
        assert(_phase() == 4);

        uint256 n = config.orionVaultsLength();
        ILiquidityOrchestrator.StatesStruct memory s = _emptyStates(n);
        for (uint256 i = 0; i < n; ++i) {
            assert(_phase() == 4);
            assert(_perform(s));
        }
        assert(_phase() == 0);
        assert(lo.getFailedEpochTokens().length == 0);
        assert(lo.epochCounter() == epochBefore + 1);
    }

    function _runLeg(bool isBuy, address[] memory legTokens, uint256 tol) internal {
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol);
        uint256 bound = legTokens.length + 1; // L + |failed| with at most one failing token
        uint256 calls;
        while (_phase() == (isBuy ? 3 : 2)) {
            assert(calls < bound);
            ++calls;
            _symbolicAdapter(isBuy ? "buy" : "sell");
            // external:execution-adapter-reports-honestly: an adapter cannot report more than the approved amount
            hevm.assume(hostile.ret() <= 2 * EST);
            address[] memory cur = _withoutFailed(legTokens);
            ILiquidityOrchestrator.StatesStruct memory s = isBuy ? _buyStates(cur) : _sellStates(cur);
            Snap memory b = _snap();
            assert(_perform(s));
            _assertLegStep(b, _snap(), cur.length, uint8(lo.executionMinibatchSize()));
        }
    }

    /// @dev LO-14: a failing adapter call (revert) leaves the frame fully reverted: token appended to the failed list
    ///      exactly once, window index and phase unchanged, no approval left, no write of the reverted frame survives.
    function check_LO_14_failureIsolation(uint8 isBuy, uint8 batch) public {
        hevm.assume(isBuy < 2 && batch >= 1 && batch <= 2);
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(batch);
        if (isBuy == 1) _toBuyingLeg();
        else _toSellingLeg();
        hostile.configure(true, EST);

        address[] memory tokens = new address[](1);
        tokens[0] = address(assetC);
        ILiquidityOrchestrator.StatesStruct memory s = isBuy == 1 ? _buyStates(tokens) : _sellStates(tokens);
        bytes32 commitBefore = lo.getEpochState().epochStateCommitment;

        Snap memory b = _snap();
        assert(_perform(s));
        Snap memory a = _snap();

        assert(a.failed == b.failed + 1);
        assert(lo.getFailedEpochTokens()[b.failed] == address(assetC));
        assert(a.phase == b.phase && a.idx == b.idx && a.done == b.done);
        assert(hostile.calls() == 0); // the adapter's own write in the reverted frame did not survive
        assert(lo.getEpochState().epochStateCommitment != commitBefore); // re-derived with the failed token in it
        assert(underlying.allowance(address(lo), address(hostile)) == 0);
        assert(assetC.allowance(address(lo), address(hostile)) == 0);
    }

    /// @dev LO-10: along a whole epoch epochCounter never decreases and increases by one exactly on the last
    ///      ProcessVaultOperations call (the other calls are covered by the arbitrary-call proof of LO-07).
    function check_LO_10_epochCounterStep(uint8 size) public {
        hevm.assume(size >= 1 && size <= 2);
        if (size == 1) _walkEpoch(1);
        else _walkEpoch(2);
    }

    function _walkEpoch(uint8 size) internal {
        hevm.prank(OWNER);
        lo.updateMinibatchSize(size);
        uint256 c0 = lo.epochCounter();
        _toProcessVaultOperations();
        assert(lo.epochCounter() == c0);
        uint256 n = config.orionVaultsLength();
        for (uint256 i = 0; i < (n + size - 1) / size; ++i) {
            assert(lo.epochCounter() == c0);
            assert(_perform(_emptyStates(n)));
        }
        assert(_phase() == 0 && lo.epochCounter() == c0 + 1);
        assert(!_performBare() || lo.epochCounter() == c0 + 1); // Idle and not due: no change
    }

    /// @dev LO-18: epoch completion with a failed token. An asset marked for removal before the epoch is dropped at
    ///      the end only if it did not fail in the epoch, i.e. the failed list is handed to completeAssetsRemoval
    ///      before it is cleared; next update time is now + epochDuration; cursors are 0.
    function check_LO_18_epochCompletion(bool cFails) public {
        hevm.prank(OWNER);
        config.removeWhitelistedAsset(address(assetC));
        _toSellingLeg();
        uint256 epochBefore = lo.epochCounter();

        address[] memory legTokens = new address[](1);
        legTokens[0] = address(assetC);
        hostile.configure(cFails, EST);
        while (_phase() == 2) assert(_perform(_sellStates(_withoutFailed(legTokens))));
        while (_phase() == 3) assert(_perform(_buyStates(_withoutFailed(legTokens))));
        assert(lo.getFailedEpochTokens().length == (cFails ? 1 : 0));
        uint256 n = config.orionVaultsLength();
        for (uint256 i = 0; i < n; ++i) assert(_perform(_emptyStates(n)));

        assert(_phase() == 0);
        assert(lo.epochCounter() == epochBefore + 1);
        assert(lo.getFailedEpochTokens().length == 0);
        assert(lo.currentMinibatchIndex() == 0 && lo.completedInCurrentMinibatch() == 0);
        assert(config.isWhitelisted(address(assetC)) == cFails);
        hevm.warp(block.timestamp + lo.epochDuration());
        assert(!lo.checkUpkeep());
        hevm.warp(block.timestamp + 1);
        assert(lo.checkUpkeep());
    }

    /// @dev LO-06: along a whole epoch driven by real calls (commitment size 1..2, vault-operations size 1..2) every
    ///      performUpkeep moves (phase before, phase after) along the allowed edges, and after every call no
    ///      approval remains (LO-15) and a non-Idle epoch has a non-empty vault list (LO-18).
    function check_LO_06_pairsAlongEpoch(uint8 commitSize, uint8 opsSize) public {
        hevm.assume(commitSize >= 1 && commitSize <= 2 && opsSize >= 1 && opsSize <= 2);
        // sizes are dispatched as literals: a symbolic window size becomes a symbolic memory offset
        if (commitSize == 1 && opsSize == 1) _pairsWalk(1, 1);
        else if (commitSize == 1) _pairsWalk(1, 2);
        else if (opsSize == 1) _pairsWalk(2, 1);
        else _pairsWalk(2, 2);
    }

    function _pairsWalk(uint8 commitSize, uint8 opsSize) internal {
        hevm.startPrank(OWNER);
        lo.updateCommitmentMinibatchSize(commitSize);
        lo.updateMinibatchSize(opsSize);
        hevm.stopPrank();
        hevm.warp(block.timestamp + 2 * EPOCH);

        uint256 n = config.orionVaultsLength();
        uint8 before_ = _phase();
        uint256 steps;
        do {
            assert(steps++ < 12);
            ILiquidityOrchestrator.StatesStruct memory s = _emptyStates(n);
            assert(before_ == 0 || before_ == 1 ? _performBare() : _perform(s));
            uint8 after_ = _phase();
            assert(_allowedPair(before_, after_));
            assert(underlying.allowance(address(lo), address(hostile)) == 0);
            if (after_ != 0) assert(lo.getEpochState().vaultsEpoch.length > 0);
            before_ = after_;
        } while (before_ != 0);
    }

    function _allowedPair(uint8 b, uint8 a) internal pure returns (bool) {
        return a == b || a == b + 1 || (b == 4 && a == 0);
    }

    /// @dev LO-06 (legs from a mid-leg state): after one first call (any adapter outcome) the cursor may sit mid-leg;
    ///      a second call with an arbitrary, not necessarily consistent, payload still obeys the step properties.
    function check_LO_06_legMidState(uint8 isBuy, uint8 batch, uint8 n, uint8 t0, uint8 t1, uint256 tol) public {
        hevm.assume(isBuy < 2 && batch >= 1 && batch <= 2 && n <= 2 && t0 < 4 && t1 < 4 && tol <= 10_000);
        // the window size is dispatched as a literal: symbolic, it becomes a symbolic memory offset
        if (batch == 1) _legMid(isBuy == 1, 1, n, t0, t1, tol);
        else _legMid(isBuy == 1, 2, n, t0, t1, tol);
    }

    function _legMid(bool isBuy, uint8 batch, uint8 n, uint8 t0, uint8 t1, uint256 tol) internal {
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(batch);
        if (isBuy) _toBuyingLeg();
        else _toSellingLeg();
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol);

        address[] memory first = new address[](2);
        first[0] = address(assetC);
        first[1] = address(assetB);
        _symbolicAdapter("first");
        ILiquidityOrchestrator.StatesStruct memory s = isBuy ? _buyStates(first) : _sellStates(first);
        s.bufferVariation = 0;
        if (!_perform(s)) return;
        if (_phase() != (isBuy ? 3 : 2)) return;

        _symbolicAdapter("second");
        if (n == 0) _legCall(isBuy, 0, batch, t0, t1);
        else if (n == 1) _legCall(isBuy, 1, batch, t0, t1);
        else _legCall(isBuy, 2, batch, t0, t1);
    }

    /// @dev LO-15: after every leg call, whatever the adapter did (revert, any reported amount), the LO has no
    ///      allowance left towards any adapter for the underlying or any leg token.
    function check_LO_15_approvalsCleared(uint8 isBuy, uint256 tol) public {
        hevm.assume(isBuy < 2 && tol <= 10_000);
        if (isBuy == 1) _toBuyingLeg();
        else _toSellingLeg();
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol);
        _symbolicAdapter("a");

        address[] memory tokens = new address[](2);
        tokens[0] = address(assetC);
        tokens[1] = address(assetB);
        ILiquidityOrchestrator.StatesStruct memory s = isBuy == 1 ? _buyStates(tokens) : _sellStates(tokens);
        s.bufferVariation = 0;
        Snap memory b = _snap();
        _perform(s); // result irrelevant: the properties hold for reverting calls too
        _assertApprovalsCleared();
        if (_phase() == b.phase) {
            // a second call continues the leg: still nothing left
            _symbolicAdapter("b");
            _perform(s);
            _assertApprovalsCleared();
        }
    }

    /// @dev LO-23 (#311): a sell that delivers `shortfall` less than its estimate, within the slippage tolerance, is
    ///      accepted and adds `-shortfall` to the epoch delta. The BuyingLeg -> ProcessVaultOperations settlement
    ///      subtracts it from `bufferAmount`: it succeeds exactly when buffer >= shortfall, and otherwise reverts with
    ///      the epoch still in BuyingLeg. `depositLiquidity` (accepted in every phase) then unblocks it, after which the settlement
    ///      succeeds and the buffer is exactly the surplus.
    function check_LO_23_depositUnblocksSettlement(uint256 buffer, uint256 shortfall) public {
        hevm.assume(shortfall >= 1 && shortfall <= EST && buffer <= 2 * EST);
        _fundBuffer(buffer);
        _toSellingLeg();
        hevm.prank(OWNER);
        lo.setSlippageTolerance(10_000); // the tolerance is owner-settable up to 100% (LO-22)
        hostile.configure(false, EST - shortfall);

        address[] memory tokens = new address[](1);
        tokens[0] = address(assetC);
        assert(_perform(_sellStates(tokens)));
        assert(_phase() == 3); // the shortfall sell was accepted

        ILiquidityOrchestrator.StatesStruct memory settle = _emptyStates(config.orionVaultsLength());
        bool ok = _perform(settle); // finishing the (empty) buy leg settles
        assert(ok == (buffer >= shortfall));
        if (ok) {
            assert(lo.bufferAmount() == buffer - shortfall);
        } else {
            assert(_phase() == 3);
            uint256 missing = shortfall - buffer;
            underlying.mint(OWNER, missing);
            hevm.prank(OWNER);
            underlying.approve(address(lo), missing);
            hevm.prank(OWNER);
            (bool deposited, ) = address(lo).call(abi.encodeCall(lo.depositLiquidity, (missing)));
            assert(deposited); // a reverting test path would pass silently, so assert it explicitly

            assert(_perform(settle));
            assert(_phase() == 4);
            assert(lo.bufferAmount() == 0);
        }
    }

    /// @dev LO-23 (guard): depositLiquidity is accepted in every phase, for any caller, moves the live buffer and the
    ///      live balance by exactly the deposited amount, and leaves the stored epoch commitment untouched.
    function check_LO_23_depositAnyPhase(uint8 phase, address caller, uint256 amount) public {
        hevm.assume(phase < 5 && amount > 0 && amount <= 1e30);
        hevm.assume(caller != address(lo));
        _driveTo(phase);
        underlying.mint(caller, amount);
        hevm.prank(caller);
        underlying.approve(address(lo), amount);

        bytes32 commitment = lo.getEpochState().epochStateCommitment;
        uint256 buffer = lo.bufferAmount();
        uint256 balance = underlying.balanceOf(address(lo));

        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.depositLiquidity, (amount)));
        assert(ok);
        assert(lo.bufferAmount() == buffer + amount);
        assert(underlying.balanceOf(address(lo)) == balance + amount);
        assert(lo.getEpochState().epochStateCommitment == commitment);
        assert(_phase() == phase);
    }
}
