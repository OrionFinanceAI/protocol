// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { VltBase } from "./VltBase.sol";
import { IOrionVault } from "../../contracts/interfaces/IOrionVault.sol";
import { OrionTransparentVault } from "../../contracts/vaults/OrionTransparentVault.sol";

/// @notice The vault's real conversion functions with the decimals offset made a free parameter (the underlying's
///         decimals are 6..18). Nothing else changes: the harness only exposes the internal functions the settlements
///         call and replaces the offset, which the real vault reads from the underlying's `decimals()`.
contract FormalConversions is OrionTransparentVault {
    uint8 public offset;

    function setOffset(uint8 o) external {
        offset = o;
    }

    function _decimalsOffset() internal view override returns (uint8) {
        return offset;
    }

    function toShares(uint256 assets, uint256 total, uint256 supply, Math.Rounding r) external view returns (uint256) {
        return _convertToSharesWithPITTotalAssets(assets, total, supply, r);
    }

    function toAssets(uint256 shares, uint256 total, uint256 supply, Math.Rounding r) external view returns (uint256) {
        return _convertToAssetsWithPITTotalAssets(shares, total, supply, r);
    }
}

/// @notice Vault arithmetic with symbolic figures (VLT-01, 02, 03, 08, 18 and FEE-05). Needs the `model` build, where
///         `Math.mulDiv` is replaced by an exact model for products below 2^256 (formal/model/Math.sol):
///         `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --solver cvc5-int --contract VltModelHalmosTest`.
///         In the default build the assumption below prunes every path and Halmos reports an ERROR (not a proof).
///         Figures are below 1e30 so every product stays below 2^256.
contract VltModelHalmosTest is VltBase {
    address internal constant U4 = address(0xB4);
    uint256 internal constant MAX = 1e30;

    /// @dev True in the `model` build: the real `mulDiv` accepts a product above 2^256, the model reverts.
    function probe() external pure returns (uint256) {
        return Math.mulDiv(type(uint256).max, 2, 4);
    }

    function _isModelBuild() internal view returns (bool) {
        try this.probe() returns (uint256) {
            return false;
        } catch {
            return true;
        }
    }

    function _conv(uint8 off) internal returns (FormalConversions c) {
        c = new FormalConversions();
        c.setOffset(off);
    }

    function _setTotal(uint256 total) internal {
        address[] memory t = new address[](0);
        uint256[] memory s = new uint256[](0);
        hevm.prank(address(lo));
        vault0.updateVaultState(t, s, total);
    }

    /* ------------------------------- VLT-01 ------------------------------- */

    /// @dev VLT-01, the conversions: with the floor mode the settlements use, shares = floor(a * (S + 10^off) / (T + 1))
    ///      and assets = floor(s * (T + 1) / (S + 10^off)), for every underlying decimals 6..18 (offset 0..12).
    function check_VLT_01_floorFormulas(uint256 x, uint256 total, uint256 supply, uint8 off) public {
        hevm.assume(_isModelBuild());
        hevm.assume(off <= 12 && x <= MAX && total <= MAX && supply <= MAX);
        FormalConversions c = _conv(off);
        assert(c.toShares(x, total, supply, Math.Rounding.Floor) == (x * (supply + 10 ** off)) / (total + 1));
        assert(c.toAssets(x, total, supply, Math.Rounding.Floor) == (x * (total + 1)) / (supply + 10 ** off));
    }

    /// @dev VLT-01, the deposit settlement: fulfillDeposit(T) mints floor(a * (S + 10^12) / (T + 1)) to the depositor,
    ///      with S the supply read at the start of the call, for symbolic amount and total.
    function check_VLT_01_depositSettlement(uint256 a, uint256 total) public {
        hevm.assume(_isModelBuild());
        hevm.assume(a > 0 && a >= config.minDepositAmount() && a <= 1e24 && total <= 1e24);
        _seed(3);
        uint256 supply = vault0.totalSupply();
        _queueDeposit(vault0, address(0xB4), a);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(total);
        assert(vault0.balanceOf(address(0xB4)) == (a * (supply + V)) / (total + 1));
    }

    /// @dev Non-vacuity of `check_VLT_01_depositSettlement`: the same path on concrete figures. A deposit of 5e6 (a 6-decimal
    ///      underlying) at total assets 1e6 into the seeded vault (supply 18e18) mints floor(5e6 * (18e18 + 1e12) / (1e6 + 1)).
    function check_VLT_01_depositSettlementControl() public {
        hevm.assume(_isModelBuild());
        _seed(3);
        _queueDeposit(vault0, address(0xB4), 5 * 10 ** 6);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(1_000_000);
        assert(vault0.balanceOf(address(0xB4)) == 89_999_915_000_084_999_915); // floor(5e6 * 18000001000000000000 / 1000001)
    }

    /// @dev VLT-01, the redemption settlement: fulfillRedeem(T) pays floor(s * (T + 1) / (S + 10^12)) to the redeemer,
    ///      with S the supply read at the start of the call, for symbolic shares and total.
    function check_VLT_01_redeemSettlement(uint256 s, uint256 total) public {
        hevm.assume(_isModelBuild());
        hevm.assume(s >= config.minRedeemAmount() && s > 0 && s <= _shares(0) && total <= 1e24);
        _seed(3);
        assert(_requestRedeem(U1, s));
        underlying.mint(address(lo), 1e30);
        uint256 supply = vault0.totalSupply();
        uint256 before = underlying.balanceOf(U1);
        hevm.prank(address(lo));
        vault0.fulfillRedeem(total);
        assert(underlying.balanceOf(U1) - before == (s * (total + 1)) / (supply + V));
    }

    /* ------------------------------- VLT-02 ------------------------------- */

    /// @dev VLT-02, arithmetic lemma, proved on its own: floor(P / d) * d <= P for d > 0.
    function check_VLT_02_lemmaFloorTimes(uint256 p, uint256 d) public {
        hevm.assume(_isModelBuild());
        hevm.assume(d > 0 && p <= MAX * MAX);
        assert((p / d) * d <= p);
    }

    /// @dev VLT-02, arithmetic lemmas, each proved on its own: cancellation of a positive factor.
    function check_VLT_02_lemmaCancel(uint256 a, uint256 b, uint256 d) public {
        hevm.assume(_isModelBuild());
        hevm.assume(d > 0 && a <= MAX && b <= MAX && d <= MAX);
        if (a * d <= b * d) assert(a <= b);
        if (a * d < b * d) assert(a < b);
    }

    /// @dev VLT-02: with the same T and S on both legs, converting assets to shares and back never returns more than
    ///      the assets (floor mode, every decimals 6..18 as a concrete offset 0..12). The solver is given the lemma
    ///      above for the first leg, `shares * (T + 1) <= assets * (S + 10^off)`, which it cannot rediscover.
    function check_VLT_02_assetsRoundTrip(uint256 x, uint256 total, uint256 supply, uint8 off) public {
        hevm.assume(_isModelBuild());
        hevm.assume(off <= 12 && x <= MAX && total <= MAX && supply <= MAX);
        if (off == 0) _assetsRT(0, x, total, supply);
        else if (off == 1) _assetsRT(1, x, total, supply);
        else if (off == 2) _assetsRT(2, x, total, supply);
        else if (off == 3) _assetsRT(3, x, total, supply);
        else if (off == 4) _assetsRT(4, x, total, supply);
        else if (off == 5) _assetsRT(5, x, total, supply);
        else if (off == 6) _assetsRT(6, x, total, supply);
        else if (off == 7) _assetsRT(7, x, total, supply);
        else if (off == 8) _assetsRT(8, x, total, supply);
        else if (off == 9) _assetsRT(9, x, total, supply);
        else if (off == 10) _assetsRT(10, x, total, supply);
        else if (off == 11) _assetsRT(11, x, total, supply);
        else if (off == 12) _assetsRT(12, x, total, supply);
    }

    function _assetsRT(uint8 o, uint256 x, uint256 total, uint256 supply) internal {
        FormalConversions c = _conv(o);
        uint256 sh = c.toShares(x, total, supply, Math.Rounding.Floor);
        hevm.assume(sh * (total + 1) <= x * (supply + 10 ** o));
        assert(c.toAssets(sh, total, supply, Math.Rounding.Floor) <= x);
    }

    /// @dev VLT-02: and converting shares to assets and back never returns more than the shares. The solver is given
    ///      instances of the lemmas above: the first leg's floor (`as * (S + 10^off) <= shares * (T + 1)`), the second
    ///      leg's floor (`back * (T + 1) <= as * (S + 10^off)`) and the cancellation of T + 1.
    function check_VLT_02_sharesRoundTrip(uint256 x, uint256 total, uint256 supply, uint8 off) public {
        hevm.assume(_isModelBuild());
        hevm.assume(off <= 12 && x <= MAX && total <= MAX && supply <= MAX);
        if (off == 0) _sharesRT(0, x, total, supply);
        else if (off == 1) _sharesRT(1, x, total, supply);
        else if (off == 2) _sharesRT(2, x, total, supply);
        else if (off == 3) _sharesRT(3, x, total, supply);
        else if (off == 4) _sharesRT(4, x, total, supply);
        else if (off == 5) _sharesRT(5, x, total, supply);
        else if (off == 6) _sharesRT(6, x, total, supply);
        else if (off == 7) _sharesRT(7, x, total, supply);
        else if (off == 8) _sharesRT(8, x, total, supply);
        else if (off == 9) _sharesRT(9, x, total, supply);
        else if (off == 10) _sharesRT(10, x, total, supply);
        else if (off == 11) _sharesRT(11, x, total, supply);
        else if (off == 12) _sharesRT(12, x, total, supply);
    }

    function _sharesRT(uint8 o, uint256 x, uint256 total, uint256 supply) internal {
        FormalConversions c = _conv(o);
        uint256 n = supply + 10 ** o;
        uint256 d = total + 1;
        uint256 as_ = c.toAssets(x, total, supply, Math.Rounding.Floor);
        uint256 back = c.toShares(as_, total, supply, Math.Rounding.Floor);
        hevm.assume(as_ * n <= x * d && back * d <= as_ * n);
        hevm.assume(back * d > x * d || back <= x);
        assert(back <= x);
    }

    /* ------------------------------- VLT-03 ------------------------------- */

    /// @dev VLT-03: every request settled by one fulfillDeposit call is priced with the same total and the supply read
    ///      before the first mint: two depositors with symbolic amounts get floor(a_i * (S + V) / (T + 1)) each, the same
    ///      S for both.
    function check_VLT_03_depositBatchUniform(uint256 a1, uint256 a2, uint256 total) public {
        hevm.assume(_isModelBuild());
        uint256 m = config.minDepositAmount();
        hevm.assume(a1 > 0 && a2 > 0 && a1 >= m && a2 >= m && a1 <= 1e24 && a2 <= 1e24 && total <= 1e24);
        _seed(3);
        uint256 supply = vault0.totalSupply();
        _queueDeposit(vault0, address(0xB4), a1);
        _queueDeposit(vault0, address(0xB5), a2);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(total);
        assert(vault0.pendingDepositCount() == 0);
        assert(vault0.balanceOf(address(0xB4)) == (a1 * (supply + V)) / (total + 1));
        assert(vault0.balanceOf(address(0xB5)) == (a2 * (supply + V)) / (total + 1));
    }

    /// @dev VLT-03 for redemptions: two redeemers with symbolic shares are paid floor(s_i * (T + 1) / (S + V)) each,
    ///      with the supply read before the first burn.
    function check_VLT_03_redeemBatchUniform(uint256 s1, uint256 s2, uint256 total) public {
        hevm.assume(_isModelBuild());
        uint256 m = config.minRedeemAmount();
        hevm.assume(s1 >= m && s2 >= m && s1 > 0 && s2 > 0 && s1 <= _shares(0) && s2 <= _shares(1) && total <= 1e24);
        _seed(3);
        assert(_requestRedeem(U1, s1));
        assert(_requestRedeem(U2, s2));
        underlying.mint(address(lo), 1e30);
        uint256 supply = vault0.totalSupply();
        uint256 b1 = underlying.balanceOf(U1);
        uint256 b2 = underlying.balanceOf(U2);
        hevm.prank(address(lo));
        vault0.fulfillRedeem(total);
        assert(vault0.pendingRedeemCount() == 0);
        assert(underlying.balanceOf(U1) - b1 == (s1 * (total + 1)) / (supply + V));
        assert(underlying.balanceOf(U2) - b2 == (s2 * (total + 1)) / (supply + V));
    }

    /* ------------------------------- VLT-18 ------------------------------- */

    /// @dev VLT-18, arithmetic lemma, proved on its own: multiplication distributes over addition, (a + e) * d = a * d + e * d
    ///      (no overflow in the range). Together with e * d >= 0 this gives monotonicity of multiplication, which the
    ///      solver cannot reliably derive by itself.
    function check_VLT_18_lemmaDistribute(uint256 a, uint256 e, uint256 d) public {
        hevm.assume(_isModelBuild());
        hevm.assume(a <= MAX && e <= MAX && d <= MAX);
        assert((a + e) * d == a * d + e * d);
    }

    /// @dev VLT-18, arithmetic lemma: multiplication preserves <=, a * d <= (a + e) * d. Proved from the distributivity lemma
    ///      above (given as an assumption instance) and e * d >= 0.
    function check_VLT_18_lemmaMonotone(uint256 a, uint256 e, uint256 d) public {
        hevm.assume(_isModelBuild());
        hevm.assume(a <= MAX && e <= MAX && d <= MAX);
        hevm.assume((a + e) * d == a * d + e * d); // lemma check_VLT_18_lemmaDistribute
        assert(a * d <= (a + e) * d);
    }

    /// @dev VLT-18, arithmetic lemma, proved on its own: floor is superadditive, floor(a / n) + floor(b / n) <= floor((a + b) / n).
    function check_VLT_18_lemmaSuperadditive(uint256 a, uint256 b, uint256 n) public {
        hevm.assume(_isModelBuild());
        hevm.assume(n > 0 && a <= MAX * MAX && b <= MAX * MAX && n <= MAX);
        assert(a / n + b / n <= (a + b) / n);
    }

    /// @dev VLT-18, the contract's side: previewRedeem(s) = floor(s * (T + 1) / (S + 10^12)) for symbolic s and T,
    ///      with S the current supply.
    function check_VLT_18_previewIsFloor(uint256 total, uint256 s) public {
        hevm.assume(_isModelBuild());
        hevm.assume(total <= MAX && s <= _shares(0));
        _seed(3);
        _setTotal(total);
        assert(vault0.previewRedeem(s) == (s * (total + 1)) / (vault0.totalSupply() + V));
    }

    /// @dev VLT-18, the arithmetic: for holdings s1 + s2 <= S (the seeded vault's supply), floor(s1 * d / n) + floor(s2 * d / n) <= d - 1 with
    ///      d = T + 1 and n = S + V > S, i.e. the previewRedeem values add up to at most T. The solver gets the lemmas
    ///      check_VLT_18_lemmaSuperadditive and check_VLT_18_lemmaDistribute as instances; the rest (division by the
    ///      constant n, floor(S * d / n) < d for S < n) it decides itself.
    function check_VLT_18_sumBound(uint256 s1, uint256 s2, uint256 total) public {
        hevm.assume(_isModelBuild());
        uint256 supply = _shares(0) + _shares(1) + _shares(2); // the seeded vault's supply
        hevm.assume(s1 + s2 <= supply && total <= MAX);
        uint256 n = supply + V;
        uint256 d = total + 1;
        uint256 q1 = (s1 * d) / n;
        uint256 q2 = (s2 * d) / n;
        hevm.assume(q1 + q2 <= ((s1 + s2) * d) / n); // lemma check_VLT_18_lemmaSuperadditive
        hevm.assume((s1 + s2) * d <= supply * d); // lemma check_VLT_18_lemmaMonotone, s1 + s2 <= S
        assert(q1 + q2 <= total);
    }

    /// @dev Non-vacuity of `check_VLT_18_sumBound`: its assumed lemma instances hold on a concrete input (so the assumptions
    ///      are satisfiable), and the bound follows.
    function check_VLT_18_sumBoundControl() public {
        hevm.assume(_isModelBuild());
        uint256 supply = _shares(0) + _shares(1) + _shares(2);
        uint256 s1 = 5e18;
        uint256 s2 = 6e18;
        uint256 total = 1e6;
        uint256 n = supply + V;
        uint256 d = total + 1;
        uint256 q1 = (s1 * d) / n;
        uint256 q2 = (s2 * d) / n;
        assert(q1 + q2 <= ((s1 + s2) * d) / n);
        assert((s1 + s2) * d <= supply * d);
        assert(q1 + q2 <= total);
        assert(q1 + q2 > 0 && q1 + q2 < total); // non-trivial: the two quotients are positive and the bound is strict
    }

    /// @dev VLT-18: the whole supply redeems for at most totalAssets.
    function check_VLT_18_wholeSupply(uint256 total) public {
        hevm.assume(_isModelBuild());
        hevm.assume(total <= MAX);
        _seed(3);
        _setTotal(total);
        assert(vault0.previewRedeem(vault0.totalSupply()) <= total);
    }

    /* ------------------------------- VLT-08 ------------------------------- */

    /// @dev VLT-08, the LO's path: updateVaultState(_, _, T) sets totalAssets to exactly T.
    function check_VLT_08_loSetsTotal(uint256 total) public {
        hevm.assume(_isModelBuild());
        hevm.assume(total <= MAX);
        _seed(1);
        _setTotal(total);
        assert(vault0.totalAssets() == total);
    }

    /// @dev VLT-08, arithmetic lemma, proved on its own: a holding s of at most the seeded supply S is worth at most the
    ///      total, floor(s * (T + 1) / (S + V)) <= T, so the decommissioned redeem never underflows totalAssets.
    function check_VLT_08_lemmaPayoutBound(uint256 total, uint256 s) public {
        hevm.assume(_isModelBuild());
        uint256 supply = _shares(0) + _shares(1) + _shares(2);
        hevm.assume(total <= 1e24 && s <= supply);
        hevm.assume(s * (total + 1) <= supply * (total + 1)); // lemma check_VLT_18_lemmaMonotone, s <= S
        assert((s * (total + 1)) / (supply + V) <= total);
    }

    /// @dev VLT-08, the decommissioned redeem: totalAssets drops by exactly previewRedeem(shares), and the LO pays that
    ///      amount to the receiver.
    function check_VLT_08_decommissionedRedeem(uint256 total, uint256 s) public {
        hevm.assume(_isModelBuild());
        hevm.assume(total <= 1e24 && s > 0 && s <= _shares(0));
        _seed(3);
        underlying.mint(address(lo), 1e30);
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        _setTotal(total); // after decommissioning: the epoch's own write of zero must not replace the symbolic total
        assert(vault0.totalAssets() == total);
        uint256 expected = vault0.previewRedeem(s);
        hevm.assume(expected <= total); // lemma check_VLT_08_lemmaPayoutBound, with previewRedeem = floor formula (VLT-18)
        uint256 bal = underlying.balanceOf(U1);
        assert(_vault(U1, abi.encodeCall(vault0.redeem, (s, U1, U1))));
        assert(vault0.totalAssets() == total - expected);
        assert(underlying.balanceOf(U1) - bal == expected);
    }

    /// @dev Non-vacuity of `check_VLT_08_decommissionedRedeem`: with a positive total the payout is positive and
    ///      totalAssets falls by exactly that amount.
    function check_VLT_08_decommissionedRedeemControl() public {
        hevm.assume(_isModelBuild());
        _seed(3);
        underlying.mint(address(lo), 1e30);
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        _setTotal(10 ** 12);
        uint256 expected = vault0.previewRedeem(_shares(0));
        assert(expected > 0);
        uint256 bal = underlying.balanceOf(U1);
        assert(_vault(U1, abi.encodeCall(vault0.redeem, (_shares(0), U1, U1))));
        assert(vault0.totalAssets() == 10 ** 12 - expected);
        assert(underlying.balanceOf(U1) - bal == expected);
    }

    /* ------------------------------- FEE-05 ------------------------------- */

    /// @dev FEE-05: updateVaultState raises both the stored and the previous high-water mark to the current share price
    ///      (convertToAssets(10 ** decimals)) when that is higher, and never lowers either; updateFeeModel resets
    ///      neither. Totals are symbolic.
    function check_FEE_05_highWaterMark(uint256 t1, uint256 t2, uint8 ft, uint16 p, uint16 m) public {
        hevm.assume(_isModelBuild());
        hevm.assume(t1 <= MAX && t2 <= MAX && ft <= 4 && p <= 10_000 && m <= 10_000);
        _seed(3);
        (, , , uint256 h0) = vault0.feeModel();
        _setTotal(t1);
        uint256 price1 = vault0.convertToAssets(10 ** vault0.decimals());
        (, , , uint256 h1) = vault0.feeModel();
        assert(h1 == (price1 > h0 ? price1 : h0));
        assert(vault0.activeFeeModel().highWaterMark == h1);

        hevm.prank(OWNER);
        vault0.updateFeeModel(ft, p, m);
        (, , , uint256 h2) = vault0.feeModel();
        assert(h2 == h1);
        assert(vault0.activeFeeModel().highWaterMark == h1); // previous model (cooldown) keeps its mark

        _setTotal(t2);
        uint256 price2 = vault0.convertToAssets(10 ** vault0.decimals());
        (, , , uint256 h3) = vault0.feeModel();
        IOrionVault.FeeModel memory old = vault0.activeFeeModel();
        assert(h3 == (price2 > h1 ? price2 : h1));
        assert(old.highWaterMark == h3); // the previous model is raised as well
    }
}
