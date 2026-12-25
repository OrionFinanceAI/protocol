// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";

/// @notice Shared fixtures for the vault proofs: three users with concrete queued amounts, a seeded vault and
///         request helpers. See VltQueueHalmosTest and VltModelHalmosTest.
abstract contract VltBase is LoBase {
    address internal constant U1 = address(0xB1);
    address internal constant U2 = address(0xB2);
    address internal constant U3 = address(0xB3);
    uint256 internal constant V = 10 ** 12; // 10 ** decimals offset (6-decimal underlying, 18-decimal shares)
    uint256 internal constant T = 1_000_000; // total assets handed to the settlements

    function _a(uint256 i) internal pure returns (uint256) {
        return (5 + i) * 10 ** 6; // 5e6, 6e6, 7e6
    }

    function _u(uint256 i) internal pure returns (address) {
        return address(uint160(0xB1 + i));
    }

    function _vault(address caller, bytes memory data) internal returns (bool ok) {
        hevm.prank(caller);
        (ok, ) = address(vault0).call(data);
    }

    function _setBatch(uint256 m) internal {
        hevm.prank(OWNER);
        config.setMaxFulfillBatchSize(m);
    }

    /// @dev Queue the first `n` of the three deposits and settle them with the LO at total assets 0, so that each
    ///      user i holds `_a(i) * V` shares (supply snapshot 0, price floor(a * V / 1)).
    function _seed(uint256 n) internal {
        _setBatch(3);
        for (uint256 i = 0; i < n; ++i) _queueDeposit(vault0, _u(i), _a(i));
        hevm.prank(address(lo));
        vault0.fulfillDeposit(0);
        assert(vault0.pendingDepositCount() == 0);
    }

    function _shares(uint256 i) internal pure returns (uint256) {
        return _a(i) * V;
    }

    function _requestRedeem(address user, uint256 shares) internal returns (bool ok) {
        hevm.prank(user);
        vault0.approve(address(vault0), shares);
        return _vault(user, abi.encodeCall(vault0.requestRedeem, (shares)));
    }

    function _pendingRedeemShares() internal view returns (uint256 sum) {
        (, uint256[] memory s) = vault0.pendingRedeemBatch(type(uint256).max);
        for (uint256 i = 0; i < s.length; ++i) sum += s[i];
    }
}
