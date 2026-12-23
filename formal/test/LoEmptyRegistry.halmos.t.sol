// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";

/// @notice LO-08 with a registry that never had a vault (#313): the due call only reschedules.
contract LoEmptyRegistryHalmosTest is LoBase {
    function _vaultCount() internal pure override returns (uint256) {
        return 0;
    }

    /// @dev From Idle with an empty registry and any timestamp, performUpkeep succeeds and the phase stays Idle.
    ///      When due, the only change is the next update time (now + epochDuration); when not due nothing changes.
    ///      Compared state: every public getter of the LO plus the epoch view and the failed list.
    function check_LO_08_emptyRegistry(uint256 t) public {
        hevm.assume(t >= block.timestamp && t < type(uint64).max);
        assert(config.orionVaultsLength() == 0);
        uint256 deadline = block.timestamp + lo.epochDuration(); // the deadline set at deployment
        hevm.warp(t);
        bool due = lo.checkUpkeep();

        uint256 epoch = lo.epochCounter();
        uint256 buffer = lo.bufferAmount();
        uint256 fees = lo.pendingProtocolFees();
        uint256 initial = lo.initialEpochBufferAmount();
        uint256 lastStart = lo.lastEpochStartTimestamp();
        uint256 duration = lo.actualEpochDuration();
        bytes32 commitment = lo.getEpochState().epochStateCommitment;

        assert(_performBare());

        assert(_phase() == 0);
        assert(lo.epochCounter() == epoch && lo.bufferAmount() == buffer && lo.pendingProtocolFees() == fees);
        assert(lo.initialEpochBufferAmount() == initial && lo.lastEpochStartTimestamp() == lastStart);
        assert(lo.actualEpochDuration() == duration);
        assert(lo.getEpochState().epochStateCommitment == commitment);
        assert(lo.getEpochState().vaultsEpoch.length == 0);
        assert(lo.getFailedEpochTokens().length == 0);
        assert(lo.currentMinibatchIndex() == 0 && lo.completedInCurrentMinibatch() == 0);

        // the next update time: unchanged when not due, now + epochDuration when due
        uint256 epochDuration = lo.epochDuration();
        if (due) {
            hevm.warp(t + epochDuration);
            assert(!lo.checkUpkeep());
            hevm.warp(t + epochDuration + 1);
            assert(lo.checkUpkeep());
        } else {
            // not rescheduled: still due exactly after the original deadline, not after t + epochDuration
            hevm.warp(deadline);
            assert(!lo.checkUpkeep());
            hevm.warp(deadline + 1);
            assert(lo.checkUpkeep());
        }
    }
}
