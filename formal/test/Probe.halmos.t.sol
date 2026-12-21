// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { FormalBase } from "./FormalBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { LiquidityOrchestrator } from "../../contracts/LiquidityOrchestrator.sol";

/// @notice Feasibility probes: exercise solver-hostile features (keccak-derived storage slots, external calls
///         through proxies, ERC-20 transfers, EnumerableSet loops) with symbolic inputs, to size future proofs.
contract ProbeHalmosTest is FormalBase {
    function setUp() public {
        _deployProtocol();
    }

    /// @dev Probe 1: symbolic amount through vault -> ERC20 (mapping slots) -> LO custody.
    function check_VLT_04_requestDeposit_accounting(uint256 assets) public {
        address investor = svm.createAddress("investor");
        hevm.assume(investor != address(0) && investor != address(lo) && investor != address(vault0));
        hevm.assume(assets > 0 && assets <= 1e30);

        underlying.mint(investor, assets);
        hevm.prank(investor);
        underlying.approve(address(vault0), assets);

        uint256 loBefore = underlying.balanceOf(address(lo));
        hevm.prank(investor);
        vault0.requestDeposit(assets);

        assert(underlying.balanceOf(address(lo)) == loBefore + assets);
        assert(vault0.pendingDepositOf(investor) == assets);
    }

    /// @dev Probe 2: arbitrary calldata from a non-admin on the LO (symbolic selector + args, delegatecall-free
    ///      here, but proxy-delegated). Only asserts "pause" specifically to keep the path count bounded.
    function check_LO_01_pause_onlyAdminOrGuardian() public {
        address caller = svm.createAddress("caller");
        hevm.assume(caller != OWNER && caller != config.guardian());
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(LiquidityOrchestrator.pause, ()));
        assert(!ok);
    }

    /// @dev Probe 3: drive the LO phase machine from Idle with a symbolic timestamp through `_handleStart`
    ///      (vault-set snapshot loop, state-commitment init) and then one commitment minibatch (keccak over vault state).
    function check_probe_performUpkeep_startAndCommit(uint256 t) public {
        hevm.assume(t > block.timestamp + 1 days && t < type(uint64).max);
        hevm.warp(t);

        hevm.prank(AUTOMATION);
        lo.performUpkeep("", "", "");
        assert(lo.currentPhase() == ILiquidityOrchestrator.LiquidityUpkeepPhase.StateCommitment);

        hevm.prank(AUTOMATION);
        lo.performUpkeep("", "", "");
    }
}
