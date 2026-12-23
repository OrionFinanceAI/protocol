// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";

/// @notice LO-22 as a Foundry fuzz test (`method: fuzz`): the slippage envelope is an arithmetic bound over three
///         wide-range inputs, where random testing over the real contracts is the better tool. The harness is the
///         one the Halmos proofs use; the Halmos cheat address equals Foundry's, so `prank`, `warp` and `assume` work.
///         Run: `forge test --root . --out formal/out-forge --cache-path formal/cache-forge --match-contract LoSlippageFuzzTest --fuzz-runs 10000`
contract LoSlippageFuzzTest is LoBase {
    uint256 internal constant BPS = 10_000;
    MockUnderlyingAsset internal assetD;

    function setUp() public override {
        super.setUp();
        assetD = new MockUnderlyingAsset(18);
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetD), address(hostilePrice), address(hostile));
    }

    function _setTolerance(uint256 tol) internal {
        hevm.prank(OWNER);
        lo.setSlippageTolerance(tol);
    }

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

    /// @dev A sell is accepted exactly when executed >= floor(est * (BPS - tol) / BPS); a rejected one is recorded as
    ///      failed once and the leg cursor does not move.
    function testFuzz_LO_22_sellEnvelope(uint256 tol, uint256 est, uint256 executed) public {
        tol = tol % (BPS + 1);
        est = est % 1e30;
        executed = executed % 2e30;
        _toSellingLeg();
        _setTolerance(tol);
        hostile.configure(false, executed);

        assertTrue(_perform(_states(false, est)));

        uint256 minAccepted = (est * (BPS - tol)) / BPS;
        bool accepted = lo.getFailedEpochTokens().length == 0;
        assertEq(accepted, executed >= minAccepted);
        if (!accepted) assertEq(lo.getFailedEpochTokens().length, 1);
    }

    /// @dev At the moment the adapter runs a buy, its allowance is exactly floor(est * (BPS + tol) / BPS), so the
    ///      adapter can never pull more; afterwards the allowance is 0.
    function testFuzz_LO_22_buyApprovalCap(uint256 tol, uint256 est, uint256 executed) public {
        tol = tol % (BPS + 1);
        est = est % 1e30;
        executed = executed % 2e30;
        _fundBuffer(3e30); // the settlement subtracts a fill above the estimate from the buffer (LO-23)
        _toBuyingLeg();
        _setTolerance(tol);
        hostile.configure(false, executed);
        hostile.watch(address(underlying));

        assertTrue(_perform(_states(true, est)));

        assertEq(hostile.lastAllowance(), (est * (BPS + tol)) / BPS);
        assertEq(underlying.allowance(address(lo), address(hostile)), 0);
    }

    /// @dev slippageTolerance is at most BPS whatever the owner passes, and only the owner can set it.
    function testFuzz_LO_22_toleranceBound(uint256 tol, address caller) public {
        hevm.assume(caller != OWNER);
        uint256 before_ = lo.slippageTolerance();

        hevm.prank(OWNER);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.setSlippageTolerance, (tol)));
        assertEq(ok, tol <= BPS);
        assertEq(lo.slippageTolerance(), ok ? tol : before_);
        assertLe(lo.slippageTolerance(), BPS);

        before_ = lo.slippageTolerance();
        hevm.prank(caller);
        (ok, ) = address(lo).call(abi.encodeCall(lo.setSlippageTolerance, (tol)));
        assertFalse(ok);
        assertEq(lo.slippageTolerance(), before_);
    }

    /// @dev The tolerance is read when an entry executes. Entry 1 (C) runs under `tol1`, then the owner changes the
    ///      tolerance to `tol2` while entry 2 (D) is still pending. The change leaves the cursor and the failed list
    ///      (identities) as they were, and entry 2 is judged against `tol2`.
    function testFuzz_LO_22_liveTolerance(uint256 tol1, uint256 tol2, uint256 est) public {
        tol1 = tol1 % (BPS + 1);
        tol2 = tol2 % (BPS + 1);
        est = est % 1e30;
        hevm.prank(OWNER);
        lo.updateExecutionMinibatchSize(1);
        _toSellingLeg();
        _setTolerance(tol1);
        hostile.configure(false, est / 2); // a fill of half the estimate: accepted only when tol >= ~5000

        address[] memory both = new address[](2);
        both[0] = address(assetC);
        both[1] = address(assetD);
        assertTrue(_perform(_states2(both, est)));
        bool cFailed = lo.getFailedEpochTokens().length == 1;
        assertEq(cFailed, est / 2 < (est * (BPS - tol1)) / BPS);

        uint16 idx = lo.currentMinibatchIndex();
        uint16 done = lo.completedInCurrentMinibatch();
        address[] memory failed = lo.getFailedEpochTokens();
        _setTolerance(tol2);
        assertEq(lo.currentMinibatchIndex(), idx);
        assertEq(lo.completedInCurrentMinibatch(), done);
        address[] memory failedAfter = lo.getFailedEpochTokens();
        assertEq(failedAfter.length, failed.length);
        if (cFailed) assertEq(failedAfter[0], failed[0]);

        // the guest drops a failed token and keeps the executed prefix
        address[] memory next = new address[](cFailed ? 1 : 2);
        next[next.length - 1] = address(assetD);
        if (!cFailed) next[0] = address(assetC);
        assertTrue(_perform(_states2(next, est)));
        bool dFailed = lo.getFailedEpochTokens().length == (cFailed ? 1 : 0) + 1;
        assertEq(dFailed, est / 2 < (est * (BPS - tol2)) / BPS);
    }

    function _states2(
        address[] memory tokens,
        uint256 est
    ) internal view returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s = _emptyStates(config.orionVaultsLength());
        uint256[] memory amounts = new uint256[](tokens.length);
        uint256[] memory ests = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; ++i) {
            amounts[i] = 1;
            ests[i] = est;
        }
        (s.sellLeg.sellingTokens, s.sellLeg.sellingAmounts, s.sellLeg.sellingEstimatedUnderlyingAmounts) = (
            tokens,
            amounts,
            ests
        );
    }

    function assertEq(address a, address b) internal pure {
        require(a == b, "assertEq(address)");
    }

    function assertTrue(bool c) internal pure {
        require(c, "assertTrue");
    }

    function assertFalse(bool c) internal pure {
        require(!c, "assertFalse");
    }

    function assertEq(uint256 a, uint256 b) internal pure {
        require(a == b, "assertEq(uint)");
    }

    function assertEq(bool a, bool b) internal pure {
        require(a == b, "assertEq(bool)");
    }

    function assertLe(uint256 a, uint256 b) internal pure {
        require(a <= b, "assertLe");
    }
}
