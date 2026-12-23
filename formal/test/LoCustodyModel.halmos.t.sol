// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { LoCustodyBase } from "./LoCustody.halmos.t.sol";

/// @notice CUS-06 with symbolic vault figures. Needs the `model` build, where `Math.mulDiv` is replaced by an exact
///         model for products below 2^256 (formal/model/Math.sol):
///         `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --contract LoCustodyModelHalmosTest`.
///         In the default build the assumption below prunes every path and Halmos reports an ERROR
///         (`revert-all`); that is not a proof.
contract LoCustodyModelHalmosTest is LoCustodyBase {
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

    /// @dev CUS-06 with every figure of the guest payload symbolic: buffer variation, protocol fees, the new
    ///      underlying portfolios and the vault fees of both vaults. The single constraint is
    ///      `sp1-guest-buffer-accounting` (the payload re-attributes exactly what it fulfils). After the epoch S_U is 0
    ///      and S_B is unchanged. Figures are below 1e15 so every product the vaults form stays below 2^256.
    function check_CUS_06_epochConservationSymbolic(
        int256 bv,
        uint256 f,
        uint256 p0,
        uint256 m0,
        uint256 p1,
        uint256 m1
    ) public {
        hevm.assume(_isModelBuild());
        hevm.assume(f <= 1e15 && p0 <= 1e15 && m0 <= 1e15 && p1 <= 1e15 && m1 <= 1e15 && bv >= -1e15 && bv <= 1e15);
        _custodyBase();
        hevm.assume(int256(lo.bufferAmount()) + bv >= 0);
        // old attributions: portfolios (D0 - FEE0, D1) and the pending deposits (500e6), all fulfilled by this epoch
        hevm.assume(int256(p0 + m0 + p1 + m1 + f) + bv == int256(D0 - FEE0 + D1 + 500 * 10 ** 6));
        uint256 feesBefore = vault0.pendingVaultFees();

        _runPayloadEpoch(_vaultPayload(bv, f, p0, m0, p1, m1));

        assert(_surplusU() == 0);
        assert(_surplusT(address(assetB)) == 0);
        assert(vault0.pendingVaultFees() == feesBefore + m0 && vault1.pendingVaultFees() == m1);
        assert(lo.bufferAmount() == uint256(int256(2 * EST - EST / 10) + bv));
    }

    struct Epoch {
        int256 bv;
        uint256 f;
        uint256 p0;
        uint256 m0;
        uint256 p1;
        uint256 m1;
    }

    function _symbolicEpoch(string memory tag) internal returns (Epoch memory e) {
        e.bv = int256(svm.createUint256(string.concat(tag, "_bv")));
        e.f = svm.createUint256(string.concat(tag, "_f"));
        e.p0 = svm.createUint256(string.concat(tag, "_p0"));
        e.m0 = svm.createUint256(string.concat(tag, "_m0"));
        e.p1 = svm.createUint256(string.concat(tag, "_p1"));
        e.m1 = svm.createUint256(string.concat(tag, "_m1"));
        hevm.assume(e.f <= 1e15 && e.p0 <= 1e15 && e.m0 <= 1e15 && e.p1 <= 1e15 && e.m1 <= 1e15);
        hevm.assume(e.bv >= -1e15 && e.bv <= 1e15);
    }

    /// @dev Guest accounting for one epoch: what the payload re-attributes (new portfolios, vault fees, protocol fees,
    ///      buffer variation) equals the old portfolios plus the deposits it fulfils, and the buffer stays non-negative.
    function _conserves(Epoch memory e, uint256 oldPortfolios, uint256 deposits) internal view returns (bool) {
        return
            int256(lo.bufferAmount()) + e.bv >= 0 &&
            int256(e.p0 + e.m0 + e.p1 + e.m1 + e.f) + e.bv == int256(oldPortfolios + deposits);
    }

    /// @dev CUS-01 from a base state with one symbolic figure, then one epoch with a fully symbolic payload. The base is
    ///      the real-call sequence of `_custodyBase` (deposits fulfilled with a vault fee and protocol fees, asset B held
    ///      for vault0, two deposits queued), with either the donation (`mode` 0) or the buffer funding (`mode` 1)
    ///      symbolic. S_U equals the donation before and after the epoch, so it is never negative, and S_B stays 0. The
    ///      payload is constrained only by `sp1-guest-buffer-accounting`. Symbolic queued deposits, and a second
    ///      symbolic epoch chained after the first, did not finish in the solver (formal/README.md), so this is not a
    ///      proof over every reachable state.
    function _symbolicBaseEpoch(uint8 mode) internal {
        hevm.assume(_isModelBuild());
        uint256 buffer = 2 * EST;
        uint256 donation = 0;
        uint256 r0 = 300 * 10 ** 6; // queued after the first epoch
        if (mode == 0) {
            donation = svm.createUint256("donation");
            hevm.assume(donation <= 1e15);
        } else if (mode == 1) {
            buffer = svm.createUint256("buffer");
            hevm.assume(buffer >= EST / 10 && buffer <= 1e15);
        }
        uint256 r1 = 200 * 10 ** 6;

        _fundBuffer(buffer);
        underlying.mint(address(lo), donation);
        _queueDeposit(vault0, USER, D0);
        _queueDeposit(vault1, USER, D1);
        assetB.mint(address(lo), XB);
        uint256 f = EST / 10;
        _runPayloadEpoch(_vaultPayload(-int256(f), f, D0 - FEE0, FEE0, D1, 0));
        _queueDeposit(vault0, USER, r0);
        _queueDeposit(vault1, USER, r1);
        assert(_surplusU() == int256(donation) && _surplusT(address(assetB)) == 0);

        Epoch memory e = _symbolicEpoch("e");
        hevm.assume(_conserves(e, D0 - FEE0 + D1, r0 + r1));
        _runPayloadEpoch(_vaultPayload(e.bv, e.f, e.p0, e.m0, e.p1, e.m1));
        assert(_surplusU() == int256(donation) && _surplusT(address(assetB)) == 0);
    }

    function check_CUS_01_symDonationEpoch() public {
        _symbolicBaseEpoch(0);
    }

    function check_CUS_01_symBufferEpoch() public {
        _symbolicBaseEpoch(1);
    }
}
