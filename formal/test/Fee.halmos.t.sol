// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { IOrionVault } from "../../contracts/interfaces/IOrionVault.sol";
import { OrionTransparentVault } from "../../contracts/vaults/OrionTransparentVault.sol";

/// @notice Fee proofs (#299): cooldown schedules (FEE-01, FEE-02), rate bounds (FEE-03, FEE-04) and vault fee
///         accounting (FEE-06). Time is symbolic: the cooldown duration and the gaps between updates and reads are
///         free (bounded by 2^64 to rule out timestamp overflow, which would revert and prove nothing).
contract FeeHalmosTest is LoBase {
    uint256 internal constant T0 = 1_000_000;
    uint256 internal constant MAX_TIME = 2 ** 64;

    function _setCooldown(uint256 d) internal {
        hevm.prank(OWNER);
        config.setFeeChangeCooldownDuration(d);
    }

    function _same(IOrionVault.FeeModel memory a, IOrionVault.FeeModel memory b) internal pure returns (bool) {
        return
            a.feeType == b.feeType &&
            a.performanceFee == b.performanceFee &&
            a.managementFee == b.managementFee &&
            a.highWaterMark == b.highWaterMark;
    }

    function _updateModel(uint8 ft, uint16 p, uint16 m) internal {
        hevm.prank(OWNER);
        vault0.updateFeeModel(ft, p, m);
    }

    function _model(uint8 ft, uint16 p, uint16 m, uint256 hwm) internal pure returns (IOrionVault.FeeModel memory) {
        return
            IOrionVault.FeeModel({
                feeType: IOrionVault.FeeType(ft),
                performanceFee: p,
                managementFee: m,
                highWaterMark: hwm
            });
    }

    /* ------------------------------- FEE-01 ------------------------------- */

    /// @dev FEE-01: after updateFeeModel at time t with cooldown c, activeFeeModel() is the previously active model for
    ///      every timestamp below t + c and the new model from t + c on; a second update during the first cooldown replaces
    ///      the pending model and keeps the model that was active before the first update as the fallback; a second update
    ///      after the cooldown makes the first model the fallback.
    function check_FEE_01_vaultCooldown(
        uint256 cooldown,
        uint8 f1,
        uint16 p1,
        uint16 m1,
        uint256 dt1,
        uint256 read1,
        uint8 f2,
        uint16 p2,
        uint16 m2,
        uint256 read2
    ) public {
        hevm.assume(cooldown < MAX_TIME && dt1 < MAX_TIME && read1 < MAX_TIME && read2 < MAX_TIME);
        hevm.assume(f1 <= 4 && f2 <= 4 && p1 <= 10_000 && m1 <= 10_000 && p2 <= 10_000 && m2 <= 10_000);
        _setCooldown(cooldown);
        hevm.warp(T0);
        IOrionVault.FeeModel memory initial = vault0.activeFeeModel();
        uint256 hwm = initial.highWaterMark;

        _updateModel(f1, p1, m1);
        IOrionVault.FeeModel memory first = _model(f1, p1, m1, hwm);
        assert(vault0.newFeeRatesTimestamp() == T0 + cooldown);

        hevm.warp(T0 + read1);
        assert(_same(vault0.activeFeeModel(), read1 < cooldown ? initial : first));

        hevm.warp(T0 + dt1);
        _updateModel(f2, p2, m2);
        IOrionVault.FeeModel memory second = _model(f2, p2, m2, hwm);
        IOrionVault.FeeModel memory fallback_ = dt1 < cooldown ? initial : first;
        assert(vault0.newFeeRatesTimestamp() == T0 + dt1 + cooldown);

        hevm.warp(T0 + dt1 + read2);
        assert(_same(vault0.activeFeeModel(), read2 < cooldown ? fallback_ : second));
    }

    /* ------------------------------- FEE-02 ------------------------------- */

    /// @dev FEE-02: the same schedule for the protocol fee pair (netting, revenue share), including the replacement
    ///      during a cooldown.
    function check_FEE_02_protocolCooldown(
        uint256 cooldown,
        uint16 n1,
        uint16 r1,
        uint256 dt1,
        uint256 read1,
        uint16 n2,
        uint16 r2,
        uint256 read2
    ) public {
        hevm.assume(cooldown < MAX_TIME && dt1 < MAX_TIME && read1 < MAX_TIME && read2 < MAX_TIME);
        hevm.assume(n1 <= 1_000 && n2 <= 1_000 && r1 <= 2_000 && r2 <= 2_000);
        _setCooldown(cooldown);
        hevm.warp(T0);
        (uint16 n0, uint16 r0) = config.activeProtocolFees();

        hevm.prank(OWNER);
        config.updateProtocolFees(n1, r1);
        assert(config.newProtocolFeeRatesTimestamp() == T0 + cooldown);
        hevm.warp(T0 + read1);
        (uint16 an, uint16 ar) = config.activeProtocolFees();
        assert(read1 < cooldown ? (an == n0 && ar == r0) : (an == n1 && ar == r1));

        hevm.warp(T0 + dt1);
        uint16 fn = dt1 < cooldown ? n0 : n1;
        uint16 fr = dt1 < cooldown ? r0 : r1;
        hevm.prank(OWNER);
        config.updateProtocolFees(n2, r2);
        assert(config.newProtocolFeeRatesTimestamp() == T0 + dt1 + cooldown);
        hevm.warp(T0 + dt1 + read2);
        (an, ar) = config.activeProtocolFees();
        assert(read2 < cooldown ? (an == fn && ar == fr) : (an == n2 && ar == r2));
    }

    /* ------------------------------- FEE-03 ------------------------------- */

    /// @dev FEE-03: updateFeeModel and factory vault creation succeed exactly when both rates are at most 10_000 and the
    ///      fee type is valid; a rejected call changes nothing.
    function check_FEE_03_rateBound(uint8 ft, uint16 p, uint16 m) public {
        bool valid = ft <= 4 && p <= 10_000 && m <= 10_000;
        IOrionVault.FeeModel memory before = vault0.activeFeeModel();
        uint256 ts = vault0.newFeeRatesTimestamp();
        hevm.prank(OWNER);
        (bool ok, ) = address(vault0).call(abi.encodeCall(vault0.updateFeeModel, (ft, p, m)));
        assert(ok == valid);
        if (!ok) {
            assert(_same(vault0.activeFeeModel(), before) && vault0.newFeeRatesTimestamp() == ts);
        } else {
            (IOrionVault.FeeType t, uint16 fp, uint16 fm, ) = vault0.feeModel();
            assert(uint8(t) == ft && fp == p && fm == m);
        }
    }

    function check_FEE_03_creationBound(uint8 ft, uint16 p, uint16 m) public {
        hevm.prank(OWNER);
        config.setMaxOrionVaults(3);
        bool valid = ft <= 4 && p <= 10_000 && m <= 10_000;
        hevm.prank(OWNER);
        (bool ok, bytes memory ret) = address(factory).call(
            abi.encodeWithSignature(
                "createVault(address,string,string,uint8,uint16,uint16,address,address,address)",
                STRATEGIST,
                "Vault2",
                "V2",
                ft,
                p,
                m,
                address(0),
                address(0),
                address(0)
            )
        );
        assert(ok == valid);
        if (ok) {
            OrionTransparentVault v = OrionTransparentVault(abi.decode(ret, (address)));
            (IOrionVault.FeeType t, uint16 fp, uint16 fm, ) = v.feeModel();
            assert(uint8(t) == ft && fp == p && fm == m);
        }
    }

    /* ------------------------------- FEE-04 ------------------------------- */

    /// @dev FEE-04: after two updateProtocolFees calls with symbolic arguments (each rejected above the maxima, so a
    ///      reverting call changes nothing), time advancing in between and a symbolic cooldown, the stored pair, the
    ///      previously active pair and the active pair are all within the maxima (1_000 netting, 2_000 revenue share),
    ///      before and after the last schedule matures. updateProtocolFees is the only writer of these four variables.
    function check_FEE_04_protocolMax(uint16 n1, uint16 r1, uint16 n2, uint16 r2, uint256 dt, uint256 cooldown) public {
        hevm.assume(dt < MAX_TIME && cooldown < MAX_TIME);
        _setCooldown(cooldown);
        hevm.warp(T0);
        hevm.prank(OWNER);
        (bool a, ) = address(config).call(abi.encodeCall(config.updateProtocolFees, (n1, r1)));
        assert(a == (n1 <= 1_000 && r1 <= 2_000));
        hevm.warp(T0 + dt);
        hevm.prank(OWNER);
        (a, ) = address(config).call(abi.encodeCall(config.updateProtocolFees, (n2, r2)));
        assert(a == (n2 <= 1_000 && r2 <= 2_000));
        assert(config.nettingFeeCoefficient() <= 1_000 && config.rsFeeCoefficient() <= 2_000);
        (uint16 an, uint16 ar) = config.activeProtocolFees();
        assert(an <= 1_000 && ar <= 2_000);
        hevm.warp(T0 + dt + cooldown);
        (an, ar) = config.activeProtocolFees();
        assert(an <= 1_000 && ar <= 2_000);
    }

    /* ------------------------------- FEE-06 ------------------------------- */

    /// @dev FEE-06: accrueVaultFees(m, p) raises pendingVaultFees by exactly m + p (only the LO may call it);
    ///      claimVaultFees(a) succeeds exactly when a > 0 and a <= pendingVaultFees, lowers it by exactly a and makes the
    ///      LO pay exactly a to the manager; over two claims the manager never receives more than was accrued.
    function check_FEE_06_accrueAndClaim(uint128 m, uint128 p, uint256 a, uint256 b) public {
        uint256 before = vault0.pendingVaultFees();
        hevm.prank(address(lo));
        vault0.accrueVaultFees(m, p);
        uint256 total = uint256(m) + uint256(p);
        assert(vault0.pendingVaultFees() == before + total);
        underlying.mint(address(lo), 2 ** 130);
        uint256 mgr0 = underlying.balanceOf(OWNER);
        uint256 lo0 = underlying.balanceOf(address(lo));

        uint256 pending = vault0.pendingVaultFees();
        hevm.prank(OWNER);
        (bool ok1, ) = address(vault0).call(abi.encodeCall(vault0.claimVaultFees, (a)));
        assert(ok1 == (a > 0 && a <= pending));
        uint256 paid = ok1 ? a : 0;
        assert(vault0.pendingVaultFees() == pending - paid);
        assert(underlying.balanceOf(OWNER) == mgr0 + paid && underlying.balanceOf(address(lo)) == lo0 - paid);

        pending = vault0.pendingVaultFees();
        hevm.prank(OWNER);
        (bool ok2, ) = address(vault0).call(abi.encodeCall(vault0.claimVaultFees, (b)));
        assert(ok2 == (b > 0 && b <= pending));
        paid += ok2 ? b : 0;
        assert(paid <= before + total);
        assert(underlying.balanceOf(OWNER) == mgr0 + paid && vault0.pendingVaultFees() == before + total - paid);
    }
}
