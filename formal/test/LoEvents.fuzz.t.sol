// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { EventsLib } from "../../contracts/libraries/EventsLib.sol";

interface VmLogs {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function recordLogs() external;

    function getRecordedLogs() external returns (Log[] memory);
}

/// @notice LO-14, the events half (`method: fuzz`): Halmos cannot observe the events of a reverted frame, Foundry can.
///         When an adapter call inside `_executeSell` / `_executeBuy` fails (the adapter reverts, or a sell is below the
///         slippage floor), the only events the LiquidityOrchestrator emits are `EpochProtocolStateHashed` and `EpochStateCommitted`
///         with the re-derived commitment: no `EpochSellExecuted` / `EpochBuyExecuted` of the reverted frame is visible. A control checks
///         that a successful entry does emit its executed event with the right figures.
///         Run: `forge test --root . --out formal/out-forge --cache-path formal/cache-forge --match-contract LoEventsFuzzTest --fuzz-runs 10000`
contract LoEventsFuzzTest is LoBase {
    VmLogs internal constant vmLogs = VmLogs(address(hevm));

    function _states(bool isBuy, uint256 est) internal view returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s = _emptyStates(config.orionVaultsLength());
        address[] memory tokens = new address[](1);
        tokens[0] = address(assetC);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1;
        uint256[] memory ests = new uint256[](1);
        ests[0] = est;
        if (isBuy)
            (s.buyLeg.buyingTokens, s.buyLeg.buyingAmounts, s.buyLeg.buyingEstimatedUnderlyingAmounts) = (
                tokens,
                amounts,
                ests
            );
        else
            (s.sellLeg.sellingTokens, s.sellLeg.sellingAmounts, s.sellLeg.sellingEstimatedUnderlyingAmounts) = (
                tokens,
                amounts,
                ests
            );
    }

    function _run(
        bool isBuy,
        bool reverts,
        uint256 est,
        uint256 executed
    ) internal returns (VmLogs.Log[] memory logs, uint256 failedBefore) {
        _fundBuffer(3e30);
        if (isBuy) _toBuyingLeg();
        else _toSellingLeg();
        hevm.prank(OWNER);
        lo.setSlippageTolerance(0);
        hostile.configure(reverts, executed);
        failedBefore = lo.getFailedEpochTokens().length;
        vmLogs.recordLogs();
        assert(_perform(_states(isBuy, est)));
        logs = vmLogs.getRecordedLogs();
    }

    function _loLogs(VmLogs.Log[] memory logs) internal view returns (VmLogs.Log[] memory out) {
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) if (logs[i].emitter == address(lo)) ++n;
        out = new VmLogs.Log[](n);
        n = 0;
        for (uint256 i = 0; i < logs.length; ++i) if (logs[i].emitter == address(lo)) out[n++] = logs[i];
    }

    /// @dev A failed entry (reverting adapter, or a sell below the floor at tolerance 0) leaves exactly two events of the
    ///      LiquidityOrchestrator: EpochProtocolStateHashed, then EpochStateCommitted carrying the stored, re-derived
    ///      commitment. A successful entry
    ///      emits exactly one executed event, with the executed, share and estimate figures.
    function testFuzz_LO_14_eventsOfRevertedFrame(bool isBuy, bool reverts, uint256 est, uint256 executed) public {
        est = est % 1e30;
        executed = executed % 2e30;
        (VmLogs.Log[] memory all, uint256 failedBefore) = _run(isBuy, reverts, est, executed);
        VmLogs.Log[] memory logs = _loLogs(all);
        bool failed = lo.getFailedEpochTokens().length == failedBefore + 1;
        assert((failed) == (reverts || (!isBuy && executed < est)));

        if (failed) {
            assert(logs.length == 2);
            assert(logs[0].topics[0] == EventsLib.EpochProtocolStateHashed.selector);
            assert(uint256(logs[0].topics[1]) == lo.epochCounter());
            assert(logs[1].topics[0] == EventsLib.EpochStateCommitted.selector);
            assert(uint256(logs[1].topics[1]) == lo.epochCounter());
            assert(logs[1].topics[2] == lo.getEpochState().epochStateCommitment);
        } else {
            uint256 executedEvents;
            for (uint256 i = 0; i < logs.length; ++i) {
                bytes32 t = logs[i].topics[0];
                assert(t != EventsLib.EpochStateCommitted.selector && t != EventsLib.EpochProtocolStateHashed.selector);
                if (t == (isBuy ? EventsLib.EpochBuyExecuted.selector : EventsLib.EpochSellExecuted.selector)) {
                    ++executedEvents;
                    assert((address(uint160(uint256(logs[i].topics[2])))) == (address(assetC)));
                    assert((uint256(logs[i].topics[3])) == (executed));
                    (uint256 shares, uint256 estimated) = abi.decode(logs[i].data, (uint256, uint256));
                    assert((shares) == (1));
                    assert((estimated) == (est));
                } else {
                    assert(t != EventsLib.EpochBuyExecuted.selector && t != EventsLib.EpochSellExecuted.selector);
                }
            }
            assert((executedEvents) == (1));
        }
    }
}
