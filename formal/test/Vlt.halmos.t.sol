// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { IOrionTransparentVault } from "../../contracts/interfaces/IOrionTransparentVault.sol";

/// @notice Vault proofs (#299), part 1: roles (VLT-09, VLT-10), closed synchronous paths (VLT-11), ERC-4626 limits
///         (VLT-12), the deposit queue (VLT-04) and cancellation bounds (VLT-13). The vaults are the real transparent
///         vaults behind the real beacon, with the real LO. Callers are never address(0). Figures that feed `Math.mulDiv` (the total assets handed to
///         updateVaultState and to the settlements) are concrete here; symbolic ones are in VltModelHalmosTest.
contract VltHalmosTest is LoBase {
    address internal constant U1 = address(0xB1);
    address internal constant U2 = address(0xB2);
    address internal constant U3 = address(0xB3);

    function _call(address caller, bytes memory data) internal returns (bool ok) {
        hevm.prank(caller);
        (ok, ) = address(vault0).call(data);
    }

    function _noTokens() internal pure returns (address[] memory t, uint256[] memory s) {
        t = new address[](0);
        s = new uint256[](0);
    }

    /* ------------------------------- VLT-09 ------------------------------- */

    /// @dev VLT-09: fulfillDeposit, fulfillRedeem, accrueVaultFees and updateVaultState revert for every caller other
    ///      than the LO, and overrideIntentForDecommissioning for every caller other than OrionConfig, in every phase.
    function check_VLT_09_loAndConfigOnly(uint8 phase, address caller, uint256 x, uint256 y) public {
        hevm.assume(phase < 5 && caller != address(0) && caller != address(lo) && caller != address(config));
        _driveTo(phase);
        (address[] memory t, uint256[] memory s) = _noTokens();
        assert(!_call(caller, abi.encodeCall(vault0.fulfillDeposit, (x))));
        assert(!_call(caller, abi.encodeCall(vault0.fulfillRedeem, (x))));
        assert(!_call(caller, abi.encodeCall(vault0.accrueVaultFees, (x, y))));
        assert(!_call(caller, abi.encodeCall(vault0.updateVaultState, (t, s, x))));
        assert(!_call(caller, abi.encodeCall(vault0.overrideIntentForDecommissioning, ())));
        assert(!vault0.isDecommissioning() && vault0.pendingVaultFees() == 0 && vault0.totalAssets() == 0);
    }

    /// @dev Non-vacuity of VLT-09: the LO gets through all four, the configuration gets through the fifth.
    function check_VLT_09_control_rolesSucceed(uint256 x, uint256 y) public {
        hevm.assume(x <= 1e30 && y <= 1e30);
        (address[] memory t, uint256[] memory s) = _noTokens();
        assert(_call(address(lo), abi.encodeCall(vault0.fulfillDeposit, (x))));
        assert(_call(address(lo), abi.encodeCall(vault0.fulfillRedeem, (x))));
        assert(_call(address(lo), abi.encodeCall(vault0.accrueVaultFees, (x, y))));
        assert(vault0.pendingVaultFees() == x + y);
        assert(_call(address(lo), abi.encodeCall(vault0.updateVaultState, (t, s, 5 * 10 ** 6))));
        assert(vault0.totalAssets() == 5 * 10 ** 6);
        assert(_call(address(config), abi.encodeCall(vault0.overrideIntentForDecommissioning, ())));
        assert(vault0.isDecommissioning());
    }

    /* ------------------------------- VLT-10 ------------------------------- */

    /// @dev VLT-10: the manager-only functions revert for every other caller (strategist and LO included), and
    ///      submitIntent for every caller other than the strategist, whatever the arguments.
    function check_VLT_10_managerAndStrategistOnly(
        uint8 phase,
        address caller,
        address a,
        uint8 ft,
        uint16 pf,
        uint16 mf,
        uint256 amount
    ) public {
        hevm.assume(phase < 5);
        hevm.assume(caller != address(0));
        _driveTo(phase);
        if (caller != OWNER) {
            assert(!_call(caller, abi.encodeCall(vault0.updateStrategist, (a))));
            assert(!_call(caller, abi.encodeCall(vault0.setDepositAccessControl, (a))));
            assert(!_call(caller, abi.encodeCall(vault0.setHolderAccessControl, (a))));
            assert(!_call(caller, abi.encodeCall(vault0.setTransferAccessControl, (a))));
            assert(!_call(caller, abi.encodeCall(vault0.updateFeeModel, (ft, pf, mf))));
            assert(!_call(caller, abi.encodeCall(vault0.claimVaultFees, (amount))));
            assert(vault0.strategist() == STRATEGIST && vault0.depositAccessControl() == address(0));
        }
        if (caller != STRATEGIST) {
            IOrionTransparentVault.IntentPosition[] memory intent = new IOrionTransparentVault.IntentPosition[](1);
            intent[0] = IOrionTransparentVault.IntentPosition({ token: address(underlying), weight: 1e6 });
            assert(!_call(caller, abi.encodeCall(vault0.submitIntent, (intent))));
        }
    }

    /// @dev Non-vacuity of VLT-10: the manager gets through updateStrategist, the access-control setters (clearing),
    ///      updateFeeModel and claimVaultFees (after fees accrued); the strategist gets through submitIntent.
    function check_VLT_10_control_rolesSucceed(address newStrategist, uint16 pf, uint16 mf, uint256 fee) public {
        hevm.assume(newStrategist != address(0) && newStrategist.code.length == 0);
        hevm.assume(pf <= 10_000 && mf <= 10_000 && fee > 0 && fee <= 1e15);
        underlying.mint(address(lo), fee);
        hevm.prank(address(lo));
        vault0.accrueVaultFees(fee, 0);
        assert(_call(OWNER, abi.encodeCall(vault0.setDepositAccessControl, (address(0)))));
        assert(_call(OWNER, abi.encodeCall(vault0.setHolderAccessControl, (address(0)))));
        assert(_call(OWNER, abi.encodeCall(vault0.setTransferAccessControl, (address(0)))));
        assert(_call(OWNER, abi.encodeCall(vault0.updateFeeModel, (0, pf, mf))));
        assert(_call(OWNER, abi.encodeCall(vault0.claimVaultFees, (fee))));
        assert(_call(OWNER, abi.encodeCall(vault0.updateStrategist, (newStrategist))));
        assert(vault0.strategist() == newStrategist);
        IOrionTransparentVault.IntentPosition[] memory intent = new IOrionTransparentVault.IntentPosition[](1);
        intent[0] = IOrionTransparentVault.IntentPosition({
            token: address(underlying),
            weight: uint32(10 ** config.strategistIntentDecimals())
        });
        assert(_call(newStrategist, abi.encodeCall(vault0.submitIntent, (intent))));
    }

    /* ------------------------------- VLT-11 ------------------------------- */

    /// @dev VLT-11: deposit, mint and withdraw revert for every caller, argument and phase; redeem reverts while the
    ///      vault is not decommissioned.
    function check_VLT_11_syncClosed(uint8 phase, address caller, uint256 x, address r, address o) public {
        hevm.assume(phase < 5 && caller != address(0));
        _driveTo(phase);
        assert(!_call(caller, abi.encodeCall(vault0.deposit, (x, r))));
        assert(!_call(caller, abi.encodeCall(vault0.mint, (x, r))));
        assert(!_call(caller, abi.encodeCall(vault0.withdraw, (x, r, o))));
        assert(!_call(caller, abi.encodeCall(vault0.redeem, (x, r, o))));
    }

    /// @dev Non-vacuity of VLT-11: once decommissioned (through the real flow) a holder redeems synchronously.
    function check_VLT_11_control_decommissionedRedeem(uint256 a) public {
        hevm.assume(a >= config.minDepositAmount() && a > 0 && a <= 1e12);
        _queueDeposit(vault0, U1, a);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(0); // the LO settles the queue: U1 holds shares, priced at an empty vault
        uint256 shares = vault0.balanceOf(U1);
        assert(shares > 0);
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        assert(_call(U1, abi.encodeCall(vault0.redeem, (shares, U1, U1))));
        assert(vault0.balanceOf(U1) == 0);
    }

    /* ------------------------------- VLT-12 ------------------------------- */

    /// @dev VLT-12: maxDeposit and maxMint are 0 outside Idle and for a vault that is decommissioning or
    ///      decommissioned; maxRedeem and maxWithdraw are 0 outside Idle unless the vault is decommissioned (then
    ///      maxRedeem is the holder's balance). Idle on a live vault: deposits are unbounded.
    function check_VLT_12_limits(uint8 phase, bool decommissioning, address who) public {
        hevm.assume(phase < 5 && who != address(0));
        if (decommissioning) {
            hevm.prank(address(config));
            vault0.overrideIntentForDecommissioning();
        }
        _driveTo(phase);
        if (phase != 0 || decommissioning) {
            assert(vault0.maxDeposit(who) == 0 && vault0.maxMint(who) == 0);
        } else {
            assert(vault0.maxDeposit(who) == type(uint256).max && vault0.maxMint(who) == type(uint256).max);
        }
        if (phase != 0) assert(vault0.maxRedeem(who) == 0 && vault0.maxWithdraw(who) == 0);
    }

    /// @dev VLT-12, decommissioned vault: maxDeposit/maxMint stay 0 and maxRedeem is the balance in every phase.
    function check_VLT_12_decommissioned(address who) public {
        hevm.assume(who != address(0));
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        assert(vault0.maxDeposit(who) == 0 && vault0.maxMint(who) == 0);
        assert(vault0.maxRedeem(who) == vault0.balanceOf(who));
    }

    /* ------------------------------- VLT-04 ------------------------------- */

    /// @dev VLT-04: requestDeposit(a) and requestDepositFor(u, a) raise the beneficiary's pending deposit by exactly a
    ///      and move exactly a underlying from the payer (msg.sender) to the LO; nothing else about other users'
    ///      queues changes.
    function check_VLT_04_requestConservation(
        address payer,
        address beneficiary,
        uint256 a,
        uint256 pre,
        bool forOther
    ) public {
        hevm.assume(payer != address(0) && payer != address(lo) && beneficiary != address(0));
        hevm.assume(a >= config.minDepositAmount() && a > 0 && a <= 1e30 && pre <= 1e30);
        address b = forOther ? beneficiary : payer;
        if (pre > 0) hevm.assume(pre >= config.minDepositAmount());
        if (pre > 0) _queueDeposit(vault0, b, pre);
        underlying.mint(payer, a);
        hevm.prank(payer);
        underlying.approve(address(vault0), a);
        uint256 payerBefore = underlying.balanceOf(payer);
        uint256 loBefore = underlying.balanceOf(address(lo));
        uint256 beforeB = vault0.pendingDepositOf(b);
        uint256 beforeOther = vault0.pendingDepositOf(U3);
        bool ok =
            forOther
                ? _call(payer, abi.encodeCall(vault0.requestDepositFor, (b, a)))
                : _call(payer, abi.encodeCall(vault0.requestDeposit, (a)));
        assert(ok);
        assert(vault0.pendingDepositOf(b) == beforeB + a);
        if (b != U3) assert(vault0.pendingDepositOf(U3) == beforeOther);
        assert(underlying.balanceOf(payer) == payerBefore - a);
        assert(underlying.balanceOf(address(lo)) == loBefore + a);
    }

    /// @dev VLT-04, no other function increases a pending deposit: an arbitrary call from an arbitrary caller leaves
    ///      the pending deposits of three users unchanged unless the selector is requestDeposit or requestDepositFor.
    function check_VLT_04_onlyRequestsIncrease(uint8 phase, address caller) public {
        hevm.assume(phase < 5 && caller != address(0));
        _queueDeposit(vault0, U1, 5 * 10 ** 6);
        _queueDeposit(vault0, U2, 7 * 10 ** 6);
        _driveTo(phase);
        uint256 p1 = vault0.pendingDepositOf(U1);
        uint256 p2 = vault0.pendingDepositOf(U2);
        uint256 p3 = vault0.pendingDepositOf(U3);
        uint256 pc = vault0.pendingDepositOf(caller);
        bytes memory data = svm.createCalldata("OrionTransparentVault");
        bytes4 sel = bytes4(data);
        _call(caller, data);
        if (sel != vault0.requestDeposit.selector && sel != vault0.requestDepositFor.selector) {
            assert(vault0.pendingDepositOf(U1) <= p1 && vault0.pendingDepositOf(U2) <= p2);
            assert(vault0.pendingDepositOf(U3) <= p3 && vault0.pendingDepositOf(caller) <= pc);
        }
    }

    /// @dev VLT-04: pendingDeposit(k) is the sum of the first min(len, k) queued amounts, in insertion order.
    function check_VLT_04_pendingDepositSum(uint256 a1, uint256 a2, uint256 a3, uint256 k) public {
        uint256 m = config.minDepositAmount();
        hevm.assume(a1 >= m && a2 >= m && a3 >= m && a1 > 0 && a2 > 0 && a3 > 0);
        hevm.assume(a1 <= 1e30 && a2 <= 1e30 && a3 <= 1e30 && k <= 5);
        _queueDeposit(vault0, U1, a1);
        _queueDeposit(vault0, U2, a2);
        _queueDeposit(vault0, U3, a3);
        assert(vault0.pendingDepositCount() == 3);
        uint256 expected = k == 0 ? 0 : (k == 1 ? a1 : (k == 2 ? a1 + a2 : a1 + a2 + a3));
        assert(vault0.pendingDeposit(k) == expected);
    }

    /* ------------------------------- VLT-13 ------------------------------- */

    /// @dev VLT-13, deposits: cancelDepositRequest(a) succeeds exactly when the system is Idle, a > 0, the caller's own
    ///      pending amount is at least a and the remainder is zero or at least the configured minimum; it returns
    ///      exactly a to the caller out of the LO and leaves other users' requests alone.
    function check_VLT_13_cancelDeposit(uint8 phase, uint256 p, uint256 a, uint256 other) public {
        uint256 m = config.minDepositAmount();
        hevm.assume(phase < 5 && p >= m && p > 0 && p <= 1e30 && other >= m && other > 0 && other <= 1e30 && a <= 2e30);
        _queueDeposit(vault0, U1, p);
        _queueDeposit(vault0, U2, other);
        _driveTo(phase);
        uint256 balBefore = underlying.balanceOf(U1);
        uint256 loBefore = underlying.balanceOf(address(lo));
        bool ok = _call(U1, abi.encodeCall(vault0.cancelDepositRequest, (a)));
        bool expected = phase == 0 && a > 0 && a <= p && (p - a == 0 || p - a >= m);
        assert(ok == expected);
        assert(vault0.pendingDepositOf(U2) == other);
        if (ok) {
            assert(vault0.pendingDepositOf(U1) == p - a);
            assert(underlying.balanceOf(U1) == balBefore + a);
            assert(underlying.balanceOf(address(lo)) == loBefore - a);
        } else {
            assert(vault0.pendingDepositOf(U1) == p && underlying.balanceOf(U1) == balBefore);
        }
    }

    /// @dev A caller without a request cannot cancel anything.
    function check_VLT_13_cancelDepositNoRequest(address caller, uint256 a) public {
        hevm.assume(caller != address(0) && caller != U1);
        _queueDeposit(vault0, U1, 5 * 10 ** 6);
        assert(!_call(caller, abi.encodeCall(vault0.cancelDepositRequest, (a))));
        assert(vault0.pendingDepositOf(U1) == 5 * 10 ** 6);
    }
}
