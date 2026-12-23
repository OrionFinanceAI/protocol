// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { IExecutionAdapter } from "../../contracts/interfaces/IExecutionAdapter.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";

/// @notice Execution adapter that really moves tokens and reports exactly what moved
///         (`external:execution-adapter-reports-honestly`). A sell pulls the asset from the caller and pays `ret`
///         underlying; a buy pulls `ret` underlying (reverting if the approval is smaller) and delivers the asset.
contract FormalMovingAdapter is IExecutionAdapter {
    IERC20 public immutable underlying;
    bool public fail;
    uint256 public ret;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
    }

    function configure(bool fail_, uint256 ret_) external {
        fail = fail_;
        ret = ret_;
    }

    function previewBuy(address, uint256) external view returns (uint256) {
        return ret;
    }

    function sell(address asset, uint256 amount) external returns (uint256) {
        if (fail) revert("adapter failure");
        IERC20(asset).transferFrom(msg.sender, address(this), amount);
        underlying.transfer(msg.sender, ret);
        return ret;
    }

    function buy(address asset, uint256 amount) external returns (uint256) {
        if (fail) revert("adapter failure");
        underlying.transferFrom(msg.sender, address(this), ret);
        IERC20(asset).transfer(msg.sender, amount);
        return ret;
    }

    // solhint-disable-next-line no-empty-blocks
    function validateExecutionAdapter(address) external pure {}
}

/// @notice CUS-08 (#298): the fill-versus-estimate accounting of leg entries.
contract LoAccountingHalmosTest is LoBase {
    MockUnderlyingAsset internal assetM; // sold
    MockUnderlyingAsset internal assetN; // bought
    FormalMovingAdapter internal adapterM;
    FormalMovingAdapter internal adapterN;

    function _setUpAssets() internal {
        assetM = new MockUnderlyingAsset(18);
        assetN = new MockUnderlyingAsset(18);
        adapterM = new FormalMovingAdapter(underlying);
        adapterN = new FormalMovingAdapter(underlying);
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetM), address(hostilePrice), address(adapterM));
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetN), address(hostilePrice), address(adapterN));
        assetM.mint(address(lo), 10); // the LO holds what it sells
        assetN.mint(address(adapterN), 10); // the adapter holds what it delivers
        underlying.mint(address(adapterM), 10 * EST); // and the underlying it pays out
        hevm.prank(OWNER);
        lo.setSlippageTolerance(10_000);
    }

    /// @dev One epoch: sell M (reported `r1`), buy N (reported `r2`), settlement with a symbolic `bufferVariation`.
    ///      Either entry may fail. For each completed entry the LO balance moves by the estimate plus delta (sell:
    ///      +est + (executed - est); buy: -est + (est - executed)); a failed entry moves nothing and adds nothing;
    ///      the buffer is untouched until the settlement, where it changes by bufferVariation plus the sum of the
    ///      completed deltas, and never again afterwards.
    function check_CUS_08_legEntryAccounting(bool sellFails, bool buyFails, uint256 r1, uint256 r2, int256 bv) public {
        hevm.assume(r1 <= 2 * EST && r2 <= 2 * EST && bv >= -int256(EST) && bv <= int256(EST));
        _fundBuffer(10 * EST);
        _setUpAssets();
        adapterM.configure(sellFails, r1);
        adapterN.configure(buyFails, r2);
        _toSellingLeg();
        uint256 buffer0 = lo.bufferAmount();

        int256 total; // sum of delta over the completed entries

        // sell leg
        address[] memory sold = new address[](1);
        sold[0] = address(assetM);
        uint256 bal = underlying.balanceOf(address(lo));
        assert(_perform(_sellStates(sold)));
        int256 moved = int256(underlying.balanceOf(address(lo))) - int256(bal);
        if (sellFails) {
            assert(moved == 0 && lo.getFailedEpochTokens().length == 1);
        } else {
            int256 delta = int256(r1) - int256(EST); // executed - estimated
            assert(moved - int256(EST) == delta); // balance differs from the estimated change by exactly delta
            total += delta;
        }
        assert(lo.bufferAmount() == buffer0);
        while (_phase() == 2) assert(_perform(_sellStates(_withoutFailed(sold))));
        assert(lo.bufferAmount() == buffer0);

        // buy leg; the settlement happens in its last call
        address[] memory bought = new address[](1);
        bought[0] = address(assetN);
        bal = underlying.balanceOf(address(lo));
        ILiquidityOrchestrator.StatesStruct memory s = _buyStates(bought);
        s.bufferVariation = bv;
        assert(_perform(s)); // first call executes (or fails) the buy entry
        moved = int256(underlying.balanceOf(address(lo))) - int256(bal);
        bool failedBuy = lo.getFailedEpochTokens().length == (sellFails ? 2 : 1) && buyFails;
        if (buyFails) {
            assert(moved == 0 && failedBuy && _phase() == 3);
            assert(lo.bufferAmount() == buffer0);
            s = _buyStates(_withoutFailed(bought));
            s.bufferVariation = bv;
            assert(_perform(s)); // settlement with an empty leg
        } else {
            int256 delta = int256(EST) - int256(r2); // estimated - executed
            assert(moved + int256(EST) == delta); // -est + delta
            total += delta;
        }
        assert(_phase() == 4);
        assert(int256(lo.bufferAmount()) == int256(buffer0) + bv + total);

        // applied exactly once: nothing moves the buffer for the rest of the epoch
        uint256 settled = lo.bufferAmount();
        while (_phase() == 4) {
            assert(_perform(_emptyStates(_epochVaultCount())));
            assert(lo.bufferAmount() == settled);
        }
        assert(_phase() == 0);
    }
}
