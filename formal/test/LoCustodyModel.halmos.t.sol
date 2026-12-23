// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { LoCustodyBase } from "./LoCustody.halmos.t.sol";

/// @notice CUS-06 with symbolic vault figures. Needs the `model` build, where `Math.mulDiv` is replaced by an exact
///         model for products below 2^256 (formal/model/Math.sol):
///         `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --contract LoCustodyModelHalmosTest`.
///         In the default build the tests are skipped (the assumption below prunes every path); a run with
///         `paths: 0` is not a proof.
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
}
