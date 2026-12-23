// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { IExecutionAdapter } from "../../contracts/interfaces/IExecutionAdapter.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
interface OrionTransparentVaultLike {
    function getPortfolio() external view returns (address[] memory, uint256[] memory);
    function pendingVaultFees() external view returns (uint256);
    function pendingDeposit(uint256) external view returns (uint256);
}

import { FormalMovingAdapter } from "./LoAccounting.halmos.t.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";

/// @notice Adapter that takes as much as it is allowed to: it pulls the whole allowance the LO granted (the
///         underlying on a buy, the asset on a sell) and reports 0. Used to bound the outflow of a leg by the approval.
contract FormalDrainAdapter is IExecutionAdapter {
    IERC20 public immutable underlying;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
    }

    function previewBuy(address, uint256) external pure returns (uint256) {
        return 0;
    }

    function sell(address asset, uint256) external returns (uint256) {
        IERC20(asset).transferFrom(msg.sender, address(this), IERC20(asset).allowance(msg.sender, address(this)));
        return 0;
    }

    function buy(address, uint256) external returns (uint256) {
        underlying.transferFrom(msg.sender, address(this), underlying.allowance(msg.sender, address(this)));
        return 0;
    }

    // solhint-disable-next-line no-empty-blocks
    function validateExecutionAdapter(address) external pure {}
}

/// @notice Base state and surplus helpers shared by the custody proofs (default build and `model` build).
abstract contract LoCustodyBase is LoBase {
    /// @dev Epoch with empty legs whose settlement accrues `f` protocol fees; the LO is funded to back them.
    function _epochWithFees(uint256 f) internal {
        underlying.mint(address(lo), f);
        _toBuyingLeg();
        ILiquidityOrchestrator.StatesStruct memory s = _emptyStates(config.orionVaultsLength());
        s.epochProtocolFees = f;
        assert(_perform(s));
        _finishVaultOperations();
    }

    address internal constant USER = address(0xB0B);
    uint256 internal constant D0 = 1000 * 10 ** 6;
    uint256 internal constant D1 = 700 * 10 ** 6;
    uint256 internal constant FEE0 = 5 * 10 ** 6; // vault0 management fee accrued in the base epoch
    uint256 internal constant XB = 7; // units of asset B the LO holds for vault0's portfolio

    function _portfolioOf(OrionTransparentVaultLike v, address token) internal view returns (uint256 shares) {
        (address[] memory tokens, uint256[] memory amounts) = v.getPortfolio();
        for (uint256 i = 0; i < tokens.length; ++i) {
            if (tokens[i] == token) shares += amounts[i];
        }
    }

    /// @dev S_U of CUS-01 for the registered transparent vaults (no decommissioned vault in these states).
    function _surplusU() internal view returns (int256) {
        uint256 liabilities = lo.bufferAmount() + lo.pendingProtocolFees();
        OrionTransparentVaultLike[2] memory vs = [
            OrionTransparentVaultLike(address(vault0)),
            OrionTransparentVaultLike(address(vault1))
        ];
        for (uint256 i = 0; i < 2; ++i) {
            liabilities +=
                _portfolioOf(vs[i], address(underlying)) +
                vs[i].pendingVaultFees() +
                vs[i].pendingDeposit(1000);
        }
        return int256(underlying.balanceOf(address(lo))) - int256(liabilities);
    }

    /// @dev S_t of CUS-07 for a leg token.
    function _surplusT(address token) internal view returns (int256) {
        uint256 held =
            _portfolioOf(OrionTransparentVaultLike(address(vault0)), token) +
                _portfolioOf(OrionTransparentVaultLike(address(vault1)), token);
        return int256(IERC20(token).balanceOf(address(lo))) - int256(held);
    }

    function _vaultPayload(
        int256 bv,
        uint256 f,
        uint256 p0,
        uint256 m0,
        uint256 p1,
        uint256 m1
    ) internal view returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s = _emptyStates(2);
        s.bufferVariation = bv;
        s.epochProtocolFees = f;
        s.vaults[0].finalTotalAssets = p0 + m0;
        s.vaults[0].managementFee = m0;
        s.vaults[0].tokens = new address[](2);
        s.vaults[0].shares = new uint256[](2);
        s.vaults[0].tokens[0] = address(underlying);
        s.vaults[0].shares[0] = p0;
        s.vaults[0].tokens[1] = address(assetB);
        s.vaults[0].shares[1] = XB;
        s.vaults[1].finalTotalAssets = p1 + m1;
        s.vaults[1].managementFee = m1;
        s.vaults[1].tokens = new address[](1);
        s.vaults[1].shares = new uint256[](1);
        s.vaults[1].tokens[0] = address(underlying);
        s.vaults[1].shares[0] = p1;
    }

    /// @dev Run one epoch (empty legs) with the given vault payload from the current Idle state.
    function _runPayloadEpoch(ILiquidityOrchestrator.StatesStruct memory s) internal {
        _toBuyingLeg();
        assert(_perform(s)); // settlement
        while (_phase() == 4) assert(_perform(s));
        assert(_phase() == 0);
    }

    /// @dev State with a non-zero buffer, protocol fees, vault fees, vault portfolios (underlying and asset B) and
    ///      pending deposits, reached through real calls: buffer funded, two deposits fulfilled in one epoch whose
    ///      payload conserves the underlying, then two new deposits queued.
    function _custodyBase() internal {
        _fundBuffer(2 * EST);
        _queueDeposit(vault0, USER, D0);
        _queueDeposit(vault1, USER, D1);
        assetB.mint(address(lo), XB);
        uint256 f = EST / 10;
        _runPayloadEpoch(_vaultPayload(-int256(f), f, D0 - FEE0, FEE0, D1, 0));
        _queueDeposit(vault0, USER, 300 * 10 ** 6);
        _queueDeposit(vault1, USER, 200 * 10 ** 6);
        assert(_surplusU() == 0 && _surplusT(address(assetB)) == 0);
        assert(vault0.pendingVaultFees() == FEE0 && lo.pendingProtocolFees() == f);
    }
}

/// @notice Custody proofs for the LiquidityOrchestrator (#298): entrypoint arithmetic (CUS-03), the outflow whitelist
///         (CUS-02) and the surplus relations (CUS-01, CUS-05, CUS-06, CUS-07).
contract LoCustodyHalmosTest is LoCustodyBase {
    /* ------------------------------ CUS-03 ------------------------------ */

    /// @dev CUS-03: depositLiquidity(a) adds exactly a to the buffer and to the LO balance; withdrawLiquidity(a)
    ///      needs a <= buffer and subtracts exactly a from both; claimProtocolFees(a) needs a <= pending fees and
    ///      subtracts exactly a from fees and balance. Amount 0 reverts in all three.
    function check_CUS_03_entrypointArithmetic(uint256 a) public {
        hevm.assume(a <= 3 * EST);
        _fundBuffer(2 * EST);
        _epochWithFees(EST);

        uint256 buffer = lo.bufferAmount();
        uint256 fees = lo.pendingProtocolFees();
        uint256 bal = underlying.balanceOf(address(lo));
        underlying.mint(OWNER, a);
        hevm.prank(OWNER);
        underlying.approve(address(lo), a);

        hevm.prank(OWNER);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.depositLiquidity, (a)));
        assert(ok == (a > 0));
        assert(lo.bufferAmount() == (ok ? buffer + a : buffer));
        assert(underlying.balanceOf(address(lo)) == (ok ? bal + a : bal));

        buffer = lo.bufferAmount();
        bal = underlying.balanceOf(address(lo));
        hevm.prank(OWNER);
        (ok, ) = address(lo).call(abi.encodeCall(lo.withdrawLiquidity, (a)));
        assert(ok == (a > 0 && a <= buffer));
        assert(lo.bufferAmount() == (ok ? buffer - a : buffer));
        assert(underlying.balanceOf(address(lo)) == (ok ? bal - a : bal));

        bal = underlying.balanceOf(address(lo));
        hevm.prank(OWNER);
        (ok, ) = address(lo).call(abi.encodeCall(lo.claimProtocolFees, (a)));
        assert(ok == (a > 0 && a <= fees));
        assert(lo.pendingProtocolFees() == (ok ? fees - a : fees));
        assert(underlying.balanceOf(address(lo)) == (ok ? bal - a : bal));
        assert(lo.bufferAmount() == (buffer >= a && a > 0 ? buffer - a : buffer));
    }

    /* ------------------------------ CUS-02 ------------------------------ */

    struct Bal {
        uint256 u;
        uint256 b;
        uint256 c;
    }

    function _bal() internal view returns (Bal memory x) {
        x = Bal(underlying.balanceOf(address(lo)), assetB.balanceOf(address(lo)), assetC.balanceOf(address(lo)));
    }

    function _fundAll() internal {
        underlying.mint(address(lo), 5 * EST);
        assetB.mint(address(lo), 5 * EST);
        assetC.mint(address(lo), 5 * EST);
    }

    function _assertNotDecreased(Bal memory x) internal view {
        Bal memory y = _bal();
        assert(y.u >= x.u && y.b >= x.b && y.c >= x.c);
    }

    function _callAs(address caller) internal returns (bytes4 sel) {
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector);
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(data);
        ok;
    }

    /// @dev CUS-02, any caller that is neither the owner, the registry nor a vault: no entrypoint lowers the LO's
    ///      underlying or leg-token balance, in every phase.
    function check_CUS_02_outflowOtherCallers(uint8 phase, address caller) public {
        hevm.assume(phase < 5);
        hevm.assume(caller != OWNER && caller != AUTOMATION && caller != address(vault0) && caller != address(vault1));
        _driveTo(phase);
        _fundAll();
        Bal memory x = _bal();
        _callAs(caller);
        _assertNotDecreased(x);
    }

    /// @dev CUS-02, the owner: only withdrawLiquidity and claimProtocolFees lower the balances; performUpkeep is the
    ///      adapter clause (`check_CUS_02_legOutflowBounded`).
    function check_CUS_02_outflowOwner(uint8 phase) public {
        hevm.assume(phase < 5);
        _driveTo(phase);
        _fundAll();
        Bal memory x = _bal();
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector && sel != lo.performUpkeep.selector);
        hevm.assume(sel != lo.withdrawLiquidity.selector && sel != lo.claimProtocolFees.selector);
        hevm.prank(OWNER);
        (bool ok, ) = address(lo).call(data);
        ok;
        _assertNotDecreased(x);
    }

    /// @dev CUS-02, the registry: everything except performUpkeep leaves the balances alone.
    function check_CUS_02_outflowRegistry(uint8 phase) public {
        hevm.assume(phase < 5);
        _driveTo(phase);
        _fundAll();
        Bal memory x = _bal();
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector && sel != lo.performUpkeep.selector);
        hevm.prank(AUTOMATION);
        (bool ok, ) = address(lo).call(data);
        ok;
        _assertNotDecreased(x);
    }

    /// @dev CUS-02, a registered vault: only the three payout entrypoints lower the balances (`withdraw` is for a
    ///      decommissioned vault and reverts for a registered one).
    function check_CUS_02_outflowVault(uint8 phase, bool second) public {
        hevm.assume(phase < 5);
        _driveTo(phase);
        _fundAll();
        Bal memory x = _bal();
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector && sel != lo.performUpkeep.selector);
        hevm.assume(sel != lo.returnDepositFunds.selector && sel != lo.transferVaultFees.selector);
        hevm.assume(sel != lo.transferRedemptionFunds.selector);
        hevm.prank(second ? address(vault1) : address(vault0));
        (bool ok, ) = address(lo).call(data);
        ok;
        _assertNotDecreased(x);
    }

    /// @dev CUS-02, the adapter clause: an adapter that takes everything it may (the whole allowance) lowers the LO's
    ///      underlying by at most floor(est * (BPS + tol) / BPS) on a buy and the leg token by at most the leg amount
    ///      on a sell; no other balance moves. est = EST; tol = 500 bps on the buy and 10000 bps on the sell, so that the entry
    ///      completes (the drain adapter reports 0) and the bound is checked on a completed leg, not a failed one.
    function check_CUS_02_legOutflowBounded(bool isBuy) public {
        MockUnderlyingAsset asset = new MockUnderlyingAsset(18);
        FormalDrainAdapter drain = new FormalDrainAdapter(underlying);
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(asset), address(hostilePrice), address(drain));
        hevm.prank(OWNER);
        lo.setSlippageTolerance(isBuy ? 500 : 10_000);
        underlying.mint(address(lo), 10 * EST);
        asset.mint(address(lo), 10);
        _fundBuffer(2 * EST);

        if (isBuy) _toBuyingLeg();
        else _toSellingLeg();
        uint256 u = underlying.balanceOf(address(lo));
        uint256 t = asset.balanceOf(address(lo));
        uint256 b = assetB.balanceOf(address(lo));
        address[] memory tokens = new address[](1);
        tokens[0] = address(asset);
        assert(_perform(isBuy ? _buyStates(tokens) : _sellStates(tokens)));
        assert(lo.getFailedEpochTokens().length == 0);

        assert(assetB.balanceOf(address(lo)) == b);
        if (isBuy) {
            assert(u - underlying.balanceOf(address(lo)) <= (EST * 10_500) / 10_000);
            assert(asset.balanceOf(address(lo)) == t);
        } else {
            assert(underlying.balanceOf(address(lo)) >= u);
            assert(t - asset.balanceOf(address(lo)) <= 1);
        }
    }

    /* ------------------- surplus relations: CUS-01, 05, 06, 07 ------------------- */

    function _callTarget(address to, address caller) internal {
        bytes memory data =
            to == address(lo)
                ? svm.createCalldata("LiquidityOrchestrator")
                : (
                    to == address(config)
                        ? svm.createCalldata("OrionConfig")
                        : svm.createCalldata("OrionTransparentVault")
                );
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector && sel != lo.performUpkeep.selector);
        hevm.prank(caller);
        (bool ok, ) = to.call(data);
        ok;
    }

    function _conserved(uint8 phase, address to, address caller) internal {
        hevm.assume(phase < 2);
        hevm.assume(caller != address(vault0) && caller != address(vault1) && caller != address(lo));
        _custodyBase();
        if (phase == 1) _toStateCommitment();
        int256 sb = _surplusT(address(assetB));
        _callTarget(to, caller);
        assert(_surplusU() == 0);
        assert(_surplusT(address(assetB)) == sb);
    }

    function check_CUS_05_entrypointToLo(uint8 phase, address caller) public {
        _conserved(phase, address(lo), caller);
    }

    function check_CUS_05_entrypointToVault0(uint8 phase, address caller) public {
        _conserved(phase, address(vault0), caller);
    }

    function check_CUS_05_entrypointToVault1(uint8 phase, address caller) public {
        _conserved(phase, address(vault1), caller);
    }

    function check_CUS_05_entrypointToConfig(uint8 phase, address caller) public {
        _conserved(phase, address(config), caller);
    }

    struct Accounts {
        uint256 fees;
        uint256 pending;
        uint256 portfolioU;
        uint256 portfolioB;
        uint256 supply;
    }

    function _accounts(OrionTransparentVaultLike v) internal view returns (Accounts memory a) {
        a = Accounts(
            v.pendingVaultFees(),
            v.pendingDeposit(1000),
            _portfolioOf(v, address(underlying)),
            _portfolioOf(v, address(assetB)),
            IERC20(address(v)).totalSupply()
        );
    }

    function _sameAccounts(Accounts memory a, Accounts memory b) internal pure returns (bool) {
        return
            a.fees == b.fees &&
            a.pending == b.pending &&
            a.portfolioU == b.portfolioU &&
            a.portfolioB == b.portfolioB &&
            a.supply == b.supply;
    }

    /// @dev CUS-04, a call into one vault (any caller, any calldata, Idle or StateCommitment) leaves the other vault's
    ///      accounts untouched, and leaves S_U unchanged (CUS-05): whatever it takes out of the LO comes out of its own
    ///      accounts. The accounts are the pending vault fees, the pending deposits, the underlying and asset B portfolio
    ///      and the share supply.
    function _isolated(uint8 phase, address to, address other, address caller) internal {
        hevm.assume(phase < 2);
        hevm.assume(caller != address(vault0) && caller != address(vault1) && caller != address(lo));
        _custodyBase();
        if (phase == 1) _toStateCommitment();
        Accounts memory before = _accounts(OrionTransparentVaultLike(other));
        _callTarget(to, caller);
        assert(_sameAccounts(before, _accounts(OrionTransparentVaultLike(other))));
        assert(_surplusU() == 0);
    }

    function check_CUS_04_callToVault0(uint8 phase, address caller) public {
        _isolated(phase, address(vault0), address(vault1), caller);
    }

    function check_CUS_04_callToVault1(uint8 phase, address caller) public {
        _isolated(phase, address(vault1), address(vault0), caller);
    }

    /// @dev CUS-04, no entrypoint of the LO (any caller that is not a vault) changes either vault's accounts.
    function check_CUS_04_callToLo(uint8 phase, address caller) public {
        hevm.assume(phase < 2);
        hevm.assume(caller != address(vault0) && caller != address(vault1) && caller != address(lo));
        _custodyBase();
        if (phase == 1) _toStateCommitment();
        Accounts memory a0 = _accounts(OrionTransparentVaultLike(address(vault0)));
        Accounts memory a1 = _accounts(OrionTransparentVaultLike(address(vault1)));
        _callTarget(address(lo), caller);
        assert(_sameAccounts(a0, _accounts(OrionTransparentVaultLike(address(vault0)))));
        assert(_sameAccounts(a1, _accounts(OrionTransparentVaultLike(address(vault1)))));
    }

    /// @dev CUS-05, the commitment steps: from Idle, the epoch start and every StateCommitment call up to the seal
    ///      leave S_U and S_B unchanged.
    function check_CUS_05_commitmentSteps(uint8 size) public {
        hevm.assume(size >= 1 && size <= 2);
        hevm.prank(OWNER);
        lo.updateCommitmentMinibatchSize(size);
        _custodyBase();
        hevm.warp(block.timestamp + 2 * EPOCH);
        while (_phase() != 2) {
            assert(_performBare());
            assert(_surplusU() == 0 && _surplusT(address(assetB)) == 0);
        }
    }

    /// @dev CUS-06: a complete epoch from the base state. The guest payload fulfils the two queued deposits (500e6),
    ///      accrues vault fees and moves `f` of the buffer into the protocol fees; its attribution conserves the
    ///      underlying (`sp1-guest-buffer-accounting`: bufferVariation + fees + new portfolios and vault fees = old
    ///      portfolios + fulfilled deposits). `f` is symbolic; the vault figures are concrete because
    ///      `updateVaultState` prices the share with a `mulDiv` over them. After the epoch S_U is 0 again (tolerance 0)
    ///      and S_B is unchanged.
    function check_CUS_06_epochConservation(uint256 f) public {
        _custodyBase();
        hevm.assume(f <= lo.bufferAmount());
        uint256 m0 = 3 * 10 ** 6;
        uint256 m1 = 2 * 10 ** 6;
        uint256 p0 = (D0 - FEE0) + 300 * 10 ** 6 - m0;
        uint256 p1 = D1 + 200 * 10 ** 6 - m1;
        // conservation: -f (buffer) + f (protocol fees) + (p0 + m0 - old p0) + (p1 + m1 - old p1) = fulfilled deposits
        assert(int256(p0 + m0 + p1 + m1) - int256(D0 - FEE0 + D1) == int256(500 * 10 ** 6));
        _runPayloadEpoch(_vaultPayload(-int256(f), f, p0, m0, p1, m1));
        assert(_surplusU() == 0);
        assert(_surplusT(address(assetB)) == 0);
        assert(vault0.pendingVaultFees() == FEE0 + m0 && vault1.pendingVaultFees() == m1);
    }

    /// @dev CUS-06 with a redemption: USER redeems all vault0 shares in the same epoch. The payout leaves the LO and
    ///      the guest attributes it away from vault0's portfolio. The payout is the vault's own formula
    ///      `shares * (T + 1) / (supply + 10^offset)`, computed here from the public getters; S_U is 0 afterwards.
    function check_CUS_06_epochWithRedeem(uint256 f) public {
        _custodyBase();
        hevm.assume(f <= lo.bufferAmount());
        uint256 shares = vault0.balanceOf(USER);
        uint256 t = 400 * 10 ** 6;
        uint256 payout =
            (shares * (t + 1)) / (vault0.totalSupply() + 10 ** (vault0.decimals() - underlying.decimals()));
        hevm.prank(USER);
        vault0.approve(address(vault0), shares);
        hevm.prank(USER);
        (bool ok, ) = address(vault0).call(abi.encodeCall(vault0.requestRedeem, (shares)));
        assert(ok);

        uint256 m0 = 3 * 10 ** 6;
        uint256 m1 = 2 * 10 ** 6;
        uint256 p0 = (D0 - FEE0) + 300 * 10 ** 6 - m0 - payout;
        uint256 p1 = D1 + 200 * 10 ** 6 - m1;
        ILiquidityOrchestrator.StatesStruct memory s = _vaultPayload(-int256(f), f, p0, m0, p1, m1);
        s.vaults[0].processRedeem = true;
        s.vaults[0].totalAssetsForRedeem = t;
        uint256 userBefore = underlying.balanceOf(USER);
        _runPayloadEpoch(s);
        assert(underlying.balanceOf(USER) == userBefore + payout);
        assert(_surplusU() == 0);
        assert(_surplusT(address(assetB)) == 0);
    }

    /// @dev CUS-06 with a sell that fills anywhere from 0 to twice its estimate, or fails. The guest attributes the
    ///      estimated proceeds to vault0 when the entry completes; the LO receives the executed amount; the difference
    ///      lands in the buffer through the epoch delta (CUS-08). S_U is 0 again at the end, with tolerance 0.
    function check_CUS_06_epochWithFill(bool fails, uint256 r) public {
        hevm.assume(r <= 2 * EST);
        _custodyBase();
        MockUnderlyingAsset m = new MockUnderlyingAsset(18);
        FormalMovingAdapter adapter = new FormalMovingAdapter(underlying);
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(m), address(hostilePrice), address(adapter));
        hevm.prank(OWNER);
        lo.setSlippageTolerance(10_000);
        m.mint(address(lo), 10);
        underlying.mint(address(adapter), 10 * EST);
        adapter.configure(fails, r);

        _toSellingLeg();
        address[] memory sold = new address[](1);
        sold[0] = address(m);
        assert(_perform(_sellStates(sold)));
        while (_phase() == 2) assert(_perform(_sellStates(_withoutFailed(sold))));
        assert(lo.getFailedEpochTokens().length == (fails ? 1 : 0));

        uint256 proceeds = fails ? 0 : EST; // estimated proceeds the guest attributes to vault0
        uint256 m0 = 3 * 10 ** 6;
        uint256 m1 = 2 * 10 ** 6;
        uint256 p0 = (D0 - FEE0) + 300 * 10 ** 6 - m0 + proceeds;
        uint256 p1 = D1 + 200 * 10 ** 6 - m1;
        ILiquidityOrchestrator.StatesStruct memory st = _vaultPayload(0, 0, p0, m0, p1, m1);
        assert(_perform(st)); // BuyingLeg -> ProcessVaultOperations (empty buy leg, settlement)
        while (_phase() == 4) assert(_perform(st));
        assert(_phase() == 0);
        assert(_surplusU() == 0);
        assert(_surplusT(address(assetB)) == 0);
    }

    /// @dev CUS-01: in Idle and in StateCommitment the surplus S_U is 0 in the base state (non-zero buffer, fees,
    ///      portfolios, vault fees, pending deposits), and a donation of `d` underlying raises it to exactly `d`, so it
    ///      is never negative. Together with CUS-05 (every entrypoint and commitment step keeps it) and CUS-06
    ///      (every epoch keeps it) this is the solvency statement for the bounded state space reached from deployment.
    function check_CUS_01_solvencyAtRest(uint8 phase, uint256 d) public {
        hevm.assume(phase < 2 && d <= 1e30);
        _custodyBase();
        if (phase == 1) _toStateCommitment();
        assert(_phase() == phase);
        assert(_surplusU() >= 0 && _surplusT(address(assetB)) >= 0);
        underlying.mint(address(lo), d);
        assert(_surplusU() == int256(d));
    }

    /// @dev CUS-07: for asset B (held by the LO for vault0's portfolio) S_B is 0 in Idle and StateCommitment and a
    ///      donation of `d` raises it to exactly `d`. That every entrypoint, commitment step and epoch leaves S_B
    ///      unchanged is asserted inside the CUS-05 and CUS-06 proofs, which start from the same state.
    function check_CUS_07_legTokenSolvency(uint8 phase, uint256 d) public {
        hevm.assume(phase < 2 && d <= 1e30);
        _custodyBase();
        if (phase == 1) _toStateCommitment();
        assert(_surplusT(address(assetB)) == 0);
        assert(_surplusT(address(assetC)) == 0);
        assetB.mint(address(lo), d);
        assert(_surplusT(address(assetB)) == int256(d));
    }

    /// @dev CUS-02 with a decommissioned vault (reached through the real flow): that vault may take funds only through
    ///      the three payouts and `withdraw`; every other selector leaves the balances alone.
    function check_CUS_02_outflowDecommissionedVault() public {
        _decommissionThroughEpoch(address(vault0));
        assert(config.isDecommissionedVault(address(vault0)));
        _fundAll();
        Bal memory x = _bal();
        bytes memory data = svm.createCalldata("LiquidityOrchestrator");
        bytes4 sel = bytes4(data);
        hevm.assume(sel != lo.upgradeToAndCall.selector && sel != lo.performUpkeep.selector);
        hevm.assume(sel != lo.returnDepositFunds.selector && sel != lo.transferVaultFees.selector);
        hevm.assume(sel != lo.transferRedemptionFunds.selector && sel != lo.withdraw.selector);
        hevm.prank(address(vault0));
        (bool ok, ) = address(lo).call(data);
        ok;
        _assertNotDecreased(x);
    }

    /// @dev CUS-02 with a decommissioned vault present: no other caller (neither owner, registry nor a vault) can lower
    ///      a balance, `withdraw` included.
    function check_CUS_02_outflowOthersWithDecommissionedVault(address caller) public {
        hevm.assume(caller != OWNER && caller != AUTOMATION && caller != address(vault0) && caller != address(vault1));
        _decommissionThroughEpoch(address(vault0));
        _fundAll();
        Bal memory x = _bal();
        _callAs(caller);
        _assertNotDecreased(x);
    }
}
