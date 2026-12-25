// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { FormalHolderAcl } from "./LoBase.sol";
import { VltBase } from "./VltBase.sol";
import { IOrionTransparentVault } from "../../contracts/interfaces/IOrionTransparentVault.sol";
import { ErrorsLib } from "../../contracts/libraries/ErrorsLib.sol";

/// @notice Vault proofs (#299), part 2: request queues, escrows and settlement (VLT-05, 06, 07, 14, 15, 16, 17, 19).
///         The queues hold up to three users (U1..U3) with concrete amounts; the symbolic inputs are the batch size,
///         the queue length, who is denylisted, the holder access-control behaviour and the caller. The totals handed to
///         the settlements are concrete (symbolic ones need the model build of VltModelHalmosTest).
contract VltQueueHalmosTest is VltBase {
    /* ------------------------------- VLT-05 ------------------------------- */

    /// @dev VLT-05, deposits: fulfillDeposit settles exactly the first min(len, maxFulfillBatchSize) requests, in queue
    ///      order, and leaves the others with their amounts; each settled request is priced with the supply snapshot
    ///      taken before the first mint of the call.
    function check_VLT_05_depositBatch(uint8 n_, uint8 m_) public {
        hevm.assume(n_ >= 1 && n_ <= 3 && m_ >= 1 && m_ <= 3);
        for (uint256 n = 1; n <= 3; ++n) {
            for (uint256 m = 1; m <= 3; ++m) {
                if (n_ == n && m_ == m) _depositBatch(n, m);
            }
        }
    }

    function _depositBatch(uint256 n, uint256 m) internal {
        for (uint256 i = 0; i < n; ++i) _queueDeposit(vault0, _u(i), _a(i));
        _setBatch(m);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(T);
        uint256 k = n < m ? n : m;
        assert(vault0.pendingDepositCount() == n - k);
        for (uint256 i = 0; i < 3; ++i) {
            if (i < k) {
                assert(vault0.pendingDepositOf(_u(i)) == 0);
                assert(vault0.balanceOf(_u(i)) == (_a(i) * V) / (T + 1));
            } else {
                assert(vault0.balanceOf(_u(i)) == 0);
                assert(vault0.pendingDepositOf(_u(i)) == (i < n ? _a(i) : 0));
            }
        }
    }

    /// @dev VLT-05, redemptions: fulfillRedeem settles exactly the first min(len, maxFulfillBatchSize) requests and
    ///      leaves the others, with their amounts, intact.
    function check_VLT_05_redeemBatch(uint8 n_, uint8 m_) public {
        hevm.assume(n_ >= 1 && n_ <= 3 && m_ >= 1 && m_ <= 3);
        for (uint256 n = 1; n <= 3; ++n) {
            for (uint256 m = 1; m <= 3; ++m) {
                if (n_ == n && m_ == m) _redeemBatch(n, m);
            }
        }
    }

    function _redeemSetup(uint256 n, uint256 m) internal {
        _seed(3);
        for (uint256 i = 0; i < n; ++i) assert(_requestRedeem(_u(i), _shares(i)));
        assert(vault0.pendingRedeemCount() == n);
        underlying.mint(address(lo), 1e18);
        _setBatch(m);
    }

    function _redeemBatch(uint256 n, uint256 m) internal {
        _redeemSetup(n, m);
        hevm.prank(address(lo));
        vault0.fulfillRedeem(T);
        uint256 kk = n < m ? n : m;
        assert(vault0.pendingRedeemCount() == n - kk);
        for (uint256 i = 0; i < 3; ++i) {
            assert(_pendingOf(_u(i)) == (i >= kk && i < n ? _shares(i) : 0));
        }
    }

    /// @dev VLT-15: pendingRedeem(k) is the sum of the first min(len, k) requests (and pendingRedeemBatch(k) lists them),
    ///      and the shares burned by fulfillRedeem are exactly the shares of the processed requests.
    function check_VLT_15_batchSums(uint8 n_, uint8 m_, uint8 k_) public {
        hevm.assume(n_ >= 1 && n_ <= 3 && m_ >= 1 && m_ <= 3 && k_ <= 4);
        for (uint256 n = 1; n <= 3; ++n) {
            for (uint256 m = 1; m <= 3; ++m) {
                for (uint256 k = 0; k <= 4; ++k) {
                    if (n_ == n && m_ == m && k_ == k) _batchSums(n, m, k);
                }
            }
        }
    }

    function _batchSums(uint256 n, uint256 m, uint256 k) internal {
        _redeemSetup(n, m);
        uint256 sumK;
        for (uint256 i = 0; i < n && i < k; ++i) sumK += _shares(i);
        assert(vault0.pendingRedeem(k) == sumK);
        (address[] memory users, uint256[] memory shs) = vault0.pendingRedeemBatch(k);
        assert(users.length == (n < k ? n : k));
        for (uint256 i = 0; i < users.length; ++i) assert(users[i] == _u(i) && shs[i] == _shares(i));
        uint256 supplyBefore = vault0.totalSupply();
        hevm.prank(address(lo));
        vault0.fulfillRedeem(T);
        uint256 kk = n < m ? n : m;
        uint256 burned;
        for (uint256 i = 0; i < kk; ++i) burned += _shares(i);
        assert(vault0.totalSupply() == supplyBefore - burned);
    }

    function _pendingOf(address user) internal view returns (uint256) {
        (address[] memory u, uint256[] memory s) = vault0.pendingRedeemBatch(type(uint256).max);
        for (uint256 i = 0; i < u.length; ++i) if (u[i] == user) return s[i];
        return 0;
    }

    /* ------------------------------- VLT-14 ------------------------------- */

    /// @dev VLT-14: for each processed redemption fulfillRedeem moves exactly floor(s * (T + 1) / (S + V)) underlying
    ///      out of the LO, to the user or, if the user's transfer fails (a denylisted recipient), to the vault as an
    ///      escrowed claim; a failing recipient never makes fulfillRedeem revert. VLT-07 invariants hold afterwards
    ///      and the claim is paid exactly once.
    function check_VLT_14_payoutIsolation(bool d1, bool d2, bool d3) public {
        _seed(3);
        for (uint256 i = 0; i < 3; ++i) assert(_requestRedeem(_u(i), _shares(i)));
        underlying.mint(address(lo), 1e18);
        underlying.setBlacklisted(U1, d1);
        underlying.setBlacklisted(U2, d2);
        underlying.setBlacklisted(U3, d3);
        uint256 supply = vault0.totalSupply();
        uint256[3] memory pay;
        for (uint256 i = 0; i < 3; ++i) pay[i] = (_shares(i) * (T + 1)) / (supply + V);
        uint256 loBefore = underlying.balanceOf(address(lo));
        uint256 vaultBefore = underlying.balanceOf(address(vault0));
        uint256[3] memory userBefore = [underlying.balanceOf(U1), underlying.balanceOf(U2), underlying.balanceOf(U3)];

        hevm.prank(address(lo));
        vault0.fulfillRedeem(T);
        bool[3] memory den = [d1, d2, d3];
        uint256 escrowed;
        for (uint256 i = 0; i < 3; ++i) {
            if (den[i]) {
                escrowed += pay[i];
                assert(underlying.balanceOf(_u(i)) == userBefore[i]);
                assert(vault0.pendingUnderlyingClaim(_u(i)) == pay[i]);
            } else {
                assert(underlying.balanceOf(_u(i)) == userBefore[i] + pay[i]);
                assert(vault0.pendingUnderlyingClaim(_u(i)) == 0);
            }
        }
        assert(underlying.balanceOf(address(lo)) == loBefore - (pay[0] + pay[1] + pay[2]));
        assert(underlying.balanceOf(address(vault0)) == vaultBefore + escrowed);
    }

    /// @dev VLT-07: after a settlement with a symbolic denylist, totalPendingUnderlyingClaims equals the sum of the
    ///      per-user claims, the vault holds at least that much underlying, and each claim is paid exactly once.
    function check_VLT_07_escrowAccounting(bool d1, bool d2, bool d3) public {
        _seed(3);
        for (uint256 i = 0; i < 3; ++i) assert(_requestRedeem(_u(i), _shares(i)));
        underlying.mint(address(lo), 1e18);
        underlying.setBlacklisted(U1, d1);
        underlying.setBlacklisted(U2, d2);
        underlying.setBlacklisted(U3, d3);
        uint256 supply = vault0.totalSupply();
        uint256[3] memory pay;
        for (uint256 i = 0; i < 3; ++i) pay[i] = (_shares(i) * (T + 1)) / (supply + V);
        hevm.prank(address(lo));
        vault0.fulfillRedeem(T);
        bool[3] memory den = [d1, d2, d3];
        uint256 escrowed;
        for (uint256 i = 0; i < 3; ++i) if (den[i]) escrowed += pay[i];
        assert(vault0.totalPendingUnderlyingClaims() == escrowed);
        assert(underlying.balanceOf(address(vault0)) >= escrowed);
        for (uint256 i = 0; i < 3; ++i) {
            if (!den[i]) continue;
            underlying.setBlacklisted(_u(i), false);
            uint256 before = underlying.balanceOf(_u(i));
            assert(_vault(_u(i), abi.encodeCall(vault0.claimUnderlying, ())));
            assert(underlying.balanceOf(_u(i)) == before + pay[i]);
            assert(vault0.pendingUnderlyingClaim(_u(i)) == 0);
            assert(!_vault(_u(i), abi.encodeCall(vault0.claimUnderlying, ())));
            escrowed -= pay[i];
            assert(vault0.totalPendingUnderlyingClaims() == escrowed);
            assert(underlying.balanceOf(address(vault0)) >= escrowed);
        }
    }

    /// @dev VLT-07, nobody else can draw on the escrow: a caller without a claim cannot claim, whatever the state.
    function check_VLT_07_noClaimNoPayout(address caller, bool d1) public {
        hevm.assume(caller != address(0) && caller != U1 && caller != U2 && caller != U3);
        _seed(3);
        for (uint256 i = 0; i < 3; ++i) assert(_requestRedeem(_u(i), _shares(i)));
        underlying.mint(address(lo), 1e18);
        underlying.setBlacklisted(U1, d1);
        hevm.prank(address(lo));
        vault0.fulfillRedeem(T);
        uint256 total = vault0.totalPendingUnderlyingClaims();
        assert(!_vault(caller, abi.encodeCall(vault0.claimUnderlying, ())));
        assert(vault0.totalPendingUnderlyingClaims() == total);
    }

    /* ------------------------------- VLT-16 / VLT-17 ------------------------------- */

    /// @dev VLT-16 and VLT-17: with a holder access-control contract whose answer is symbolic (allow, deny, revert, empty,
    ///      oversized or non-boolean return), fulfillDeposit never reverts because of it; each processed request mints
    ///      floor(a * (S + V) / (T + 1)) shares, to the user when the answer is exactly `true` and otherwise to the vault
    ///      with an equal pending share claim; claimShares releases the claim once, and only when the user may hold.
    function check_VLT_16_mintOrEscrow(uint8 mode, uint8 n) public {
        hevm.assume(mode < 6 && n >= 1 && n <= 3);
        FormalHolderAcl acl = new FormalHolderAcl();
        hevm.prank(OWNER);
        vault0.setHolderAccessControl(address(acl));
        for (uint256 i = 0; i < n; ++i) _queueDeposit(vault0, _u(i), _a(i));
        acl.setMode(mode);
        _setBatch(3);
        uint256 supplyBefore = vault0.totalSupply();
        hevm.prank(address(lo));
        (bool ok, ) = address(vault0).call(abi.encodeCall(vault0.fulfillDeposit, (T)));
        assert(ok);
        bool allowed = mode == 0;
        uint256 minted;
        for (uint256 i = 0; i < n; ++i) {
            uint256 s = (_a(i) * (supplyBefore + V)) / (T + 1);
            minted += s;
            if (allowed) {
                assert(vault0.balanceOf(_u(i)) == s && vault0.pendingShareClaim(_u(i)) == 0);
            } else {
                assert(vault0.balanceOf(_u(i)) == 0 && vault0.pendingShareClaim(_u(i)) == s);
            }
        }
        assert(vault0.totalSupply() == supplyBefore + minted);
        assert(vault0.totalPendingShareClaims() == (allowed ? 0 : minted));
        assert(vault0.balanceOf(address(vault0)) == (allowed ? 0 : minted));
        if (!allowed) {
            // the claim is released exactly once, and only when the holder check now passes
            assert(!_vault(U1, abi.encodeCall(vault0.claimShares, ())));
            acl.setMode(0);
            uint256 claim = vault0.pendingShareClaim(U1);
            assert(_vault(U1, abi.encodeCall(vault0.claimShares, ())));
            assert(vault0.balanceOf(U1) == claim && vault0.pendingShareClaim(U1) == 0);
            assert(!_vault(U1, abi.encodeCall(vault0.claimShares, ())));
            assert(vault0.totalPendingShareClaims() == minted - claim);
        }
    }

    /// @dev VLT-17: fulfillDeposit never reverts because of the holder access-control contract, whatever it does.
    function check_VLT_17_settlementLiveness(uint8 mode) public {
        hevm.assume(mode < 6);
        FormalHolderAcl acl = new FormalHolderAcl();
        hevm.prank(OWNER);
        vault0.setHolderAccessControl(address(acl));
        _queueDeposit(vault0, U1, _a(0));
        acl.setMode(mode);
        _setBatch(3);
        hevm.prank(address(lo));
        (bool ok, ) = address(vault0).call(abi.encodeCall(vault0.fulfillDeposit, (T)));
        assert(ok);
        assert(vault0.pendingDepositCount() == 0);
        assert(vault0.balanceOf(U1) + vault0.pendingShareClaim(U1) == (_a(0) * V) / (T + 1));
    }

    /// @dev VLT-17: requestDeposit reverts with ShareHoldNotAllowed and maxDeposit is 0 whenever the holder check does
    ///      not return exactly `true`; fulfillRedeem does not consult the holder access control.
    function check_VLT_17_holderCheckEffects(uint8 mode) public {
        hevm.assume(mode < 6);
        _seed(1);
        FormalHolderAcl acl = new FormalHolderAcl();
        hevm.prank(OWNER);
        vault0.setHolderAccessControl(address(acl));
        acl.setMode(mode);
        underlying.mint(U2, 10 * 10 ** 6);
        hevm.prank(U2);
        underlying.approve(address(vault0), 10 * 10 ** 6);
        hevm.prank(U2);
        (bool ok, bytes memory ret) = address(vault0).call(abi.encodeCall(vault0.requestDeposit, (10 * 10 ** 6)));
        if (mode == 0) {
            assert(ok && vault0.maxDeposit(U2) == type(uint256).max);
        } else {
            assert(!ok && vault0.maxDeposit(U2) == 0);
            assert(bytes4(ret) == ErrorsLib.ShareHoldNotAllowed.selector);
        }
        // redemptions never call the holder access control
        assert(_requestRedeem(U1, _shares(0)));
        underlying.mint(address(lo), 1e18);
        hevm.prank(address(lo));
        (ok, ) = address(vault0).call(abi.encodeCall(vault0.fulfillRedeem, (T)));
        assert(ok && vault0.pendingRedeemCount() == 0);
    }

    /* ------------------------------- VLT-06 ------------------------------- */

    /// @dev State for VLT-06: U1 and U2 have queued redemptions, U3 holds an escrowed share claim (settled while the
    ///      holder check said no); no share was donated, so the vault's balance equals queue plus claims.
    function _escrowState() internal returns (FormalHolderAcl acl) {
        _seed(2);
        acl = new FormalHolderAcl();
        hevm.prank(OWNER);
        vault0.setHolderAccessControl(address(acl));
        acl.setMode(0);
        _queueDeposit(vault0, U3, _a(2));
        acl.setMode(1);
        hevm.prank(address(lo));
        vault0.fulfillDeposit(T);
        acl.setMode(0);
        assert(_requestRedeem(U1, _shares(0)));
        assert(_requestRedeem(U2, _shares(1) / 2));
        assert(vault0.totalPendingShareClaims() > 0);
        assert(vault0.balanceOf(address(vault0)) == _pendingRedeemShares() + vault0.totalPendingShareClaims());
    }

    /// @dev VLT-06: from that state, any call by any caller keeps the vault's share balance at or above the queued
    ///      redemptions plus the share claims, with equality unless shares were sent to the vault directly (transfer or
    ///      transferFrom). The LO's settlement calls are covered by the next test.
    function check_VLT_06_escrowInvariant(address caller) public {
        hevm.assume(caller != address(0) && caller != address(lo) && caller != address(vault0));
        _escrowState();
        bytes memory data = svm.createCalldata("OrionTransparentVault");
        bytes4 sel = bytes4(data);
        _vault(caller, data);
        uint256 need = _pendingRedeemShares() + vault0.totalPendingShareClaims();
        assert(vault0.balanceOf(address(vault0)) >= need);
        if (sel != vault0.transfer.selector && sel != vault0.transferFrom.selector) {
            assert(vault0.balanceOf(address(vault0)) == need);
        }
    }

    /// @dev VLT-06 under settlement: fulfillRedeem burns exactly the processed shares and the balance still equals queue
    ///      plus claims; fulfillDeposit with a failing holder check adds exactly the minted shares to both sides.
    function check_VLT_06_settlementKeepsEscrow(bool redeem, uint8 m_) public {
        hevm.assume(m_ >= 1 && m_ <= 3);
        for (uint256 m = 1; m <= 3; ++m) {
            if (m_ == m) _settlementKeepsEscrow(redeem, m);
        }
    }

    function _settlementKeepsEscrow(bool redeem, uint256 m) internal {
        FormalHolderAcl acl = _escrowState();
        underlying.mint(address(lo), 1e18);
        _setBatch(m);
        if (redeem) {
            hevm.prank(address(lo));
            vault0.fulfillRedeem(T);
        } else {
            _queueDeposit(vault0, address(0xC1), 6 * 10 ** 6);
            acl.setMode(1);
            hevm.prank(address(lo));
            vault0.fulfillDeposit(T);
        }
        assert(vault0.balanceOf(address(vault0)) == _pendingRedeemShares() + vault0.totalPendingShareClaims());
    }

    /// @dev VLT-06 movements: requestRedeem(s) moves exactly s shares from the caller into the vault, and
    ///      cancelRedeemRequest(s) returns exactly s.
    function check_VLT_06_requestAndCancel(uint256 s, uint256 c) public {
        _seed(1);
        hevm.assume(s > 0 && s <= _shares(0) && c > 0 && c <= s);
        uint256 vaultBefore = vault0.balanceOf(address(vault0));
        bool ok = _requestRedeem(U1, s);
        assert(ok);
        assert(vault0.balanceOf(U1) == _shares(0) - s && vault0.balanceOf(address(vault0)) == vaultBefore + s);
        uint256 rem = s - c;
        bool cancelled = _vault(U1, abi.encodeCall(vault0.cancelRedeemRequest, (c)));
        uint256 minRedeem = config.minRedeemAmount();
        assert(cancelled == (rem == 0 || rem >= minRedeem));
        if (cancelled) {
            assert(
                vault0.balanceOf(U1) == _shares(0) - s + c && vault0.balanceOf(address(vault0)) == vaultBefore + s - c
            );
        }
    }

    /// @dev VLT-13, redemptions: cancelRedeemRequest(s) succeeds exactly when the system is Idle, s > 0, the caller's own
    ///      pending shares are at least s and the remainder is zero or at least the configured minimum; it returns exactly
    ///      s shares from the vault's escrow and leaves other users' requests alone; a caller without a request cannot
    ///      cancel.
    function check_VLT_13_cancelRedeem(uint8 phase, address caller, uint256 s) public {
        hevm.assume(phase < 5 && caller != address(0) && caller != address(vault0));
        _seed(2);
        assert(_requestRedeem(U1, _shares(0)));
        assert(_requestRedeem(U2, _shares(1)));
        _driveTo(phase);
        uint256 own = caller == U1 ? _shares(0) : (caller == U2 ? _shares(1) : 0);
        uint256 other = caller == U1 ? _shares(1) : _shares(0);
        address otherUser = caller == U1 ? U2 : U1;
        uint256 minRedeem = config.minRedeemAmount();
        uint256 balBefore = vault0.balanceOf(caller);
        uint256 escrowBefore = vault0.balanceOf(address(vault0));
        bool ok = _vault(caller, abi.encodeCall(vault0.cancelRedeemRequest, (s)));
        bool expected = phase == 0 && s > 0 && s <= own && (own - s == 0 || own - s >= minRedeem);
        assert(ok == expected);
        if (caller != U1 && caller != U2) assert(!ok);
        assert(_pendingOf(otherUser) == other);
        if (ok) {
            assert(_pendingOf(caller) == own - s);
            assert(vault0.balanceOf(caller) == balBefore + s);
            assert(vault0.balanceOf(address(vault0)) == escrowBefore - s);
        } else {
            assert(_pendingOf(caller) == own);
            assert(vault0.balanceOf(caller) == balBefore);
        }
    }

    /* ------------------------------- VLT-08 ------------------------------- */

    /// @dev A vault with recorded total assets, two queued redemptions, an escrowed share claim (U3) and a queued deposit
    ///      (U1), so that the claim, cancel and request paths are reachable for the users among the symbolic callers.
    function _richState() internal {
        _escrowState();
        hevm.prank(address(lo));
        vault0.updateVaultState(new address[](0), new uint256[](0), 5 * 10 ** 6);
        _queueDeposit(vault0, U1, _a(0));
    }

    function _totalAssetsUnchangedByAnyCall(address caller) internal {
        bytes memory data = svm.createCalldata("OrionTransparentVault");
        hevm.assume(bytes4(data) != vault0.redeem.selector);
        uint256 before = vault0.totalAssets();
        _vault(caller, data);
        assert(vault0.totalAssets() == before);
    }

    /// @dev VLT-08: on a live vault no call by anyone but the LO (any selector, any arguments) changes totalAssets.
    function check_VLT_08_liveOnlyLoChangesTotal(address caller) public {
        hevm.assume(caller != address(0) && caller != address(lo) && caller != address(vault0));
        _richState();
        _totalAssetsUnchangedByAnyCall(caller);
    }

    /// @dev VLT-08: on a decommissioned vault no call by anyone but the LO other than redeem changes totalAssets (redeem
    ///      is covered in VltModelHalmosTest).
    function check_VLT_08_decommissionedOnlyLoChangesTotal(address caller) public {
        hevm.assume(caller != address(0) && caller != address(lo) && caller != address(vault0));
        _richState();
        // decommissioning completes only once no request is queued: the requests are cancelled, the escrowed share claim stays
        assert(_vault(U1, abi.encodeCall(vault0.cancelDepositRequest, (_a(0)))));
        assert(_vault(U1, abi.encodeCall(vault0.cancelRedeemRequest, (_shares(0)))));
        assert(_vault(U2, abi.encodeCall(vault0.cancelRedeemRequest, (_shares(1) / 2))));
        assert(vault0.pendingDepositCount() == 0 && vault0.pendingRedeemCount() == 0);
        assert(vault0.totalPendingShareClaims() > 0);
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        _totalAssetsUnchangedByAnyCall(caller);
    }

    /* ------------------------------- VLT-19 ------------------------------- */

    /// @dev VLT-19: submitIntent accepts an intent exactly when it is non-empty, has no duplicate token, only
    ///      whitelisted tokens and weights summing to 10**strategistIntentDecimals; otherwise it reverts and the
    ///      previous intent stays. Tokens range over the three whitelisted assets and one that is not.
    function check_VLT_19_intentValidity(uint8 len_, uint8 t0, uint8 t1, uint32 w0, uint32 w1) public {
        hevm.assume(len_ <= 2 && t0 < 4 && t1 < 4);
        for (uint256 len = 0; len <= 2; ++len) {
            if (len_ == len) _intent(len, t0, t1, w0, w1);
        }
    }

    function _tok(uint8 t) internal view returns (address) {
        if (t == 0) return address(underlying);
        if (t == 1) return address(assetB);
        if (t == 2) return address(assetC);
        return address(0xDEAD);
    }

    function _intent(uint256 len, uint8 t0, uint8 t1, uint32 w0, uint32 w1) internal {
        IOrionTransparentVault.IntentPosition[] memory intent = new IOrionTransparentVault.IntentPosition[](len);
        if (len > 0) intent[0] = IOrionTransparentVault.IntentPosition({ token: _tok(t0), weight: w0 });
        if (len > 1) intent[1] = IOrionTransparentVault.IntentPosition({ token: _tok(t1), weight: w1 });
        (address[] memory before, ) = vault0.getIntent();
        bool ok = _vault(STRATEGIST, abi.encodeCall(vault0.submitIntent, (intent)));
        bool valid = len > 0 && t0 < 3;
        uint256 total = w0;
        if (len > 1) {
            valid = valid && t1 < 3 && t0 != t1;
            total += w1;
        }
        valid = valid && total == 10 ** uint256(config.strategistIntentDecimals());
        assert(ok == valid);
        (address[] memory after_, uint32[] memory weights) = vault0.getIntent();
        if (ok) {
            assert(after_.length == len && weights.length == len);
            assert(after_[0] == _tok(t0) && weights[0] == w0);
            if (len > 1) assert(after_[1] == _tok(t1) && weights[1] == w1);
        } else {
            assert(after_.length == before.length);
        }
    }
}
