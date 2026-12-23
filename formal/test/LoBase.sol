// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { FormalBase } from "./FormalBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { IExecutionAdapter } from "../../contracts/interfaces/IExecutionAdapter.sol";
import { IOrionVault } from "../../contracts/interfaces/IOrionVault.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { IOrionHolderAccessControl } from "../../contracts/interfaces/IOrionAccessControl.sol";
import { OrionTransparentVault } from "../../contracts/vaults/OrionTransparentVault.sol";
import { MockSP1Verifier } from "../../contracts/test/MockSP1Verifier.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";

/// @notice Callback model shared by the hostile contracts: when called, it makes one call to `reenterTarget` with
///         `reenterData` and ignores the outcome (the properties must hold whether the callback succeeds or not).
abstract contract Reentrant {
    address public reenterTarget;
    bytes public reenterData;
    uint256 public calls;

    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    /// @dev Functions the protocol reads through a `view` interface run in a static context and cannot write
    ///      storage, so they do not count their calls; the mutating ones call `_count()` first.
    function _count() internal {
        ++calls;
    }

    /// @dev Callback for functions the protocol reads through a `view` interface (static context: no storage write is
    ///      possible, and neither is one by the callee).
    function _reenter() internal {
        if (reenterTarget != address(0)) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, ) = reenterTarget.call(reenterData);
            ok;
        }
    }

    bool private _inCallback;

    /// @dev Callback for mutating functions. A callback made while a callback of the same contract is running is
    ///      skipped: the model has depth one per hostile contract (without it a callback that triggers its own hook
    ///      recurses until gas runs out, which the symbolic executor does not model).
    function _reenterOnce() internal {
        if (!_inCallback) {
            _inCallback = true;
            _reenter();
            _inCallback = false;
        }
    }
}

/// @notice Execution adapter whose behaviour the proof controls. It models a hostile adapter: it can revert, report
///         any executed amount, and call back into the protocol (reentrancy) while it is being called.
contract FormalExecutionAdapter is IExecutionAdapter, Reentrant {
    bool public fail;
    uint256 public ret;

    /// @dev Token whose allowance (LO -> this adapter) is recorded at call time; 0 disables the recording.
    address public watched;
    uint256 public lastAllowance;

    function configure(bool fail_, uint256 ret_) external {
        fail = fail_;
        ret = ret_;
    }

    function watch(address token) external {
        watched = token;
    }

    function _hook() internal {
        _count();
        if (watched != address(0)) lastAllowance = IERC20(watched).allowance(msg.sender, address(this));
        _reenterOnce();
        if (fail) revert("adapter failure");
    }

    /// @inheritdoc IExecutionAdapter
    function previewBuy(address, uint256) external view returns (uint256) {
        return ret;
    }

    /// @inheritdoc IExecutionAdapter
    function buy(address, uint256) external returns (uint256) {
        _hook();
        return ret;
    }

    /// @inheritdoc IExecutionAdapter
    function sell(address, uint256) external returns (uint256) {
        _hook();
        return ret;
    }

    /// @inheritdoc IExecutionAdapter
    // solhint-disable-next-line no-empty-blocks
    function validateExecutionAdapter(address) external pure {}
}

/// @notice Price adapter that returns a valid price and calls back into the protocol while it is queried. The
///         registry reads it through a `view` interface, so the EVM runs it in a static context.
contract FormalPriceAdapter is Reentrant {
    function getPriceData(address) external returns (uint256, uint8) {
        _reenter();
        return (1e14, 14);
    }

    function validatePriceAdapter(address) external {
        _reenter();
    }
}

/// @notice Vault the proof controls. Every function the LiquidityOrchestrator calls on a vault during an epoch is
///         implemented, answers with a benign value (pending queues non-empty so that the fulfil paths run) and calls
///         back into the protocol first. `manager()` is the vault itself, so it passes the manager check of
///         `OrionConfig.removeOrionVault`. It is registered through the factory role (`vault-factories-honest`).
contract FormalVault is Reentrant {
    function manager() external view returns (address) {
        return address(this);
    }

    function overrideIntentForDecommissioning() external {
        _count();
        _reenterOnce();
    }

    function activeFeeModel() external returns (IOrionVault.FeeModel memory m) {
        _reenter();
        return m;
    }

    function getPortfolio() external returns (address[] memory t, uint256[] memory s) {
        _reenter();
        return (t, s);
    }

    function getIntent() external returns (address[] memory t, uint32[] memory w) {
        _reenter();
        return (t, w);
    }

    function pendingRedeemBatch(uint256) external returns (address[] memory u, uint256[] memory s) {
        _reenter();
        return (u, s);
    }

    function pendingDeposit(uint256) external returns (uint256) {
        _reenter();
        return 1;
    }

    function pendingRedeem(uint256) external returns (uint256) {
        _reenter();
        return 1;
    }

    function totalSupply() external returns (uint256) {
        _reenter();
        return 0;
    }

    function totalAssets() external returns (uint256) {
        _reenter();
        return 0;
    }

    function pendingRedeemCount() external returns (uint256) {
        _reenter();
        return 0;
    }

    function pendingDepositCount() external returns (uint256) {
        _reenter();
        return 0;
    }

    function fulfillRedeem(uint256) external {
        _count();
        _reenterOnce();
    }

    function fulfillDeposit(uint256) external {
        _count();
        _reenterOnce();
    }

    function accrueVaultFees(uint256, uint256) external {
        _count();
        _reenterOnce();
    }

    function updateVaultState(address[] calldata, uint256[] calldata, uint256) external {
        _count();
        _reenterOnce();
    }
}

/// @notice Holder access control whose answer the proof picks: 0 true, 1 false, 2 revert, 3 empty return data,
///         4 oversized return data, 5 not a boolean (the word 2).
contract FormalHolderAcl is IOrionHolderAccessControl {
    uint8 public mode;

    function setMode(uint8 m) external {
        mode = m;
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IOrionHolderAccessControl).interfaceId || id == type(IERC165).interfaceId;
    }

    // solhint-disable-next-line no-complex-fallback
    function canHoldShares(address) external view returns (bool) {
        uint8 m = mode;
        if (m == 0) return true;
        if (m == 1) return false;
        if (m == 2) revert("acl revert");
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            if eq(m, 3) {
                return(0, 0)
            }
            if eq(m, 4) {
                return(0, 4096)
            }
            mstore(0, 2)
            return(0, 32)
        }
    }
}

/// @notice Shared harness for the LiquidityOrchestrator phase-machine proofs (issue #297).
///         Adds to `FormalBase`: an accepting SP1 verifier (an `external:sp1-verifier-sound` model), a third asset
///         (`assetC`) behind a controllable hostile adapter, and helpers that drive the real LO into each phase with
///         concrete setup so that every proof starts from a reachable state and only the interesting inputs are symbolic.
abstract contract LoBase is FormalBase {
    MockUnderlyingAsset internal assetC; // 18 decimals, adapter = hostile
    FormalExecutionAdapter internal hostile;
    FormalPriceAdapter internal hostilePrice;

    uint256 internal constant EPOCH = 1 days;

    function setUp() public virtual {
        _deployProtocol();

        address verifier = address(new MockSP1Verifier());
        hevm.prank(OWNER);
        lo.updateVerifier(verifier);

        assetC = new MockUnderlyingAsset(18);
        hostile = new FormalExecutionAdapter();
        hostilePrice = new FormalPriceAdapter();
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetC), address(hostilePrice), address(hostile));
    }

    /* ----------------------------- payload helpers ---------------------------- */

    function _vaults(uint256 n) internal pure returns (ILiquidityOrchestrator.VaultState[] memory v) {
        v = new ILiquidityOrchestrator.VaultState[](n);
    }

    function _emptyStates(uint256 nVaults) internal pure returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s.vaults = _vaults(nVaults);
    }

    /// @dev Call performUpkeep as AUTOMATION with a payload whose input commitment is the stored one and whose
    ///      output commitment matches `s` (what the SP1 guest would produce).
    function _perform(ILiquidityOrchestrator.StatesStruct memory s) internal returns (bool ok) {
        bytes memory statesBytes = abi.encode(s);
        bytes memory pv = abi.encode(
            ILiquidityOrchestrator.PublicValuesStruct({
                inputCommitment: lo.getEpochState().epochStateCommitment,
                outputCommitment: keccak256(statesBytes)
            })
        );
        hevm.prank(AUTOMATION);
        (ok, ) = address(lo).call(abi.encodeCall(lo.performUpkeep, (pv, "", statesBytes)));
    }

    /// @dev Call performUpkeep with empty arguments (Idle and StateCommitment never read them).
    function _performBare() internal returns (bool ok) {
        hevm.prank(AUTOMATION);
        (ok, ) = address(lo).call(abi.encodeCall(lo.performUpkeep, ("", "", "")));
    }

    function _phase() internal view returns (uint8) {
        return uint8(lo.currentPhase());
    }

    /* ------------------------------ drive to phase ---------------------------- */

    function _toStateCommitment() internal {
        hevm.warp(block.timestamp + 2 * EPOCH);
        bool ok = _performBare();
        assert(ok && _phase() == 1);
    }

    function _toSellingLeg() internal {
        _toStateCommitment();
        uint256 n = config.orionVaultsLength();
        uint256 step = lo.commitmentMinibatchSize();
        for (uint256 i = 0; i < n; i += step) {
            bool ok = _performBare();
            assert(ok);
        }
        assert(_phase() == 2);
    }

    function _toBuyingLeg() internal {
        _toSellingLeg();
        bool ok = _perform(_emptyStates(config.orionVaultsLength()));
        assert(ok && _phase() == 3);
    }

    function _toProcessVaultOperations() internal {
        _toBuyingLeg();
        bool ok = _perform(_emptyStates(config.orionVaultsLength()));
        assert(ok && _phase() == 4);
    }

    /// @dev Vaults in the current epoch's snapshot (differs from the registry once a vault finished decommissioning).
    function _epochVaultCount() internal view returns (uint256) {
        return lo.getEpochState().vaultsEpoch.length;
    }

    /// @dev Run ProcessVaultOperations to the end with empty vault states (processRedeem false, no tokens).
    function _finishVaultOperations() internal {
        while (_phase() == 4) {
            bool ok = _perform(_emptyStates(_epochVaultCount()));
            assert(ok);
        }
        assert(_phase() == 0);
    }

    /// @dev Start decommissioning `v` (owner is the vault manager, system Idle) and run one full epoch with empty
    ///      queues, so the final vault state is empty and `completeVaultDecommissioning` runs through the real flow.
    function _decommissionThroughEpoch(address v) internal {
        hevm.prank(OWNER);
        config.removeOrionVault(v);
        _toProcessVaultOperations();
        _finishVaultOperations();
    }

    /// @dev Reach phase `p` (0..4) from the freshly deployed protocol.
    function _driveTo(uint8 p) internal {
        if (p == 0) return;
        if (p == 1) return _toStateCommitment();
        if (p == 2) return _toSellingLeg();
        if (p == 3) return _toBuyingLeg();
        _toProcessVaultOperations();
    }

    /* ------------------------------- leg helpers ------------------------------ */

    uint256 internal constant EST = 1e12;

    function _token(uint8 sel) internal view returns (address) {
        if (sel == 0) return address(underlying);
        if (sel == 1) return address(assetB);
        return address(assetC);
    }

    /// @dev Leg with the given tokens, amount 1 each and a fixed underlying estimate.
    function _leg(
        address[] memory tokens
    ) internal pure returns (address[] memory, uint256[] memory amounts, uint256[] memory ests) {
        amounts = new uint256[](tokens.length);
        ests = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; ++i) {
            amounts[i] = 1;
            ests[i] = EST;
        }
        return (tokens, amounts, ests);
    }

    function _sellStates(address[] memory tokens) internal view returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s = _emptyStates(config.orionVaultsLength());
        (s.sellLeg.sellingTokens, s.sellLeg.sellingAmounts, s.sellLeg.sellingEstimatedUnderlyingAmounts) = _leg(tokens);
    }

    function _buyStates(address[] memory tokens) internal view returns (ILiquidityOrchestrator.StatesStruct memory s) {
        s = _emptyStates(config.orionVaultsLength());
        (s.buyLeg.buyingTokens, s.buyLeg.buyingAmounts, s.buyLeg.buyingEstimatedUnderlyingAmounts) = _leg(tokens);
    }

    /// @dev What the SP1 guest produces after failures (`external:sp1-guest-skips-failed-tokens`): the original leg
    ///      without the tokens in the failed list. Tokens are distinct, so the executed prefix stays in place.
    function _withoutFailed(address[] memory tokens) internal view returns (address[] memory out) {
        address[] memory failed = lo.getFailedEpochTokens();
        out = new address[](tokens.length);
        uint256 n;
        for (uint256 i = 0; i < tokens.length; ++i) {
            bool isFailed;
            for (uint256 j = 0; j < failed.length; ++j) {
                if (failed[j] == tokens[i]) isFailed = true;
            }
            if (!isFailed) out[n++] = tokens[i];
        }
        assembly {
            mstore(out, n)
        }
    }

    /// @dev Symbolic adapter behaviour for the next call.
    function _symbolicAdapter(string memory tag) internal {
        bool fail = svm.createBool(string.concat("fail_", tag));
        uint256 ret = svm.createUint256(string.concat("ret_", tag));
        hostile.configure(fail, ret);
    }

    /// @dev Put `amount` of underlying into the LO buffer through the public entrypoint (any phase).
    function _fundBuffer(uint256 amount) internal {
        if (amount == 0) return;
        underlying.mint(OWNER, amount);
        hevm.prank(OWNER);
        underlying.approve(address(lo), amount);
        hevm.prank(OWNER);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.depositLiquidity, (amount)));
        assert(ok);
    }

    /* ------------------- independent recomputation of the commitment ------------------ */

    /// @dev Storage slots of the LO (proxy storage, `forge inspect ... storage-layout`): the running fold of the vault
    ///      leaves and the commitment cursor. Read with `load`; a layout change makes the proofs that use them fail.
    uint256 internal constant SLOT_PARTIAL_VAULTS_HASH = 26;
    uint256 internal constant SLOT_COMMITMENT_CURSOR = 27;

    function _partialHash() internal view returns (bytes32) {
        return hevm.load(address(lo), bytes32(SLOT_PARTIAL_VAULTS_HASH));
    }

    function _cursor() internal view returns (uint256) {
        return uint256(hevm.load(address(lo), bytes32(SLOT_COMMITMENT_CURSOR))) & 0xffff;
    }

    function _redeemsHash(OrionTransparentVault v) internal view returns (bytes32) {
        (, uint256[] memory shares) = v.pendingRedeemBatch(config.maxFulfillBatchSize());
        return keccak256(abi.encode(shares));
    }

    function _portfolioHash(OrionTransparentVault v) internal view returns (bytes32) {
        (address[] memory tokens, uint256[] memory shares) = v.getPortfolio();
        return keccak256(abi.encode(tokens, shares));
    }

    function _intentHash(OrionTransparentVault v) internal view returns (bytes32) {
        (address[] memory tokens, uint32[] memory weights) = v.getIntent();
        return keccak256(abi.encode(tokens, weights));
    }

    /// @dev Vault leaf as the SP1 guest recomputes it from the vault's public getters (transparent vaults).
    function _expectedLeaf(address a, IOrionVault.FeeModel memory fm) internal view returns (bytes32) {
        OrionTransparentVault v = OrionTransparentVault(a);
        return
            keccak256(
                abi.encode(
                    a,
                    false,
                    config.isDecommissioningVault(a),
                    uint8(fm.feeType),
                    fm.performanceFee,
                    fm.managementFee,
                    fm.highWaterMark,
                    _redeemsHash(v),
                    v.pendingDeposit(config.maxFulfillBatchSize()),
                    v.totalSupply(),
                    v.totalAssets(),
                    _portfolioHash(v),
                    _intentHash(v)
                )
            );
    }

    /// @dev Left fold of the first `k` leaves of the epoch's vault list: h = keccak(h, leaf).
    function _expectedFold(uint256 k) internal view returns (bytes32 h) {
        ILiquidityOrchestrator.EpochStateView memory es = lo.getEpochState();
        for (uint256 i = 0; i < k; ++i) {
            h = keccak256(abi.encode(h, _expectedLeaf(es.vaultsEpoch[i], es.vaultFeeModels[i])));
        }
    }

    function _expectedAssetsHash() internal view returns (bytes32 h) {
        address[] memory assets = config.getAllWhitelistedAssets();
        for (uint256 i = 0; i < assets.length; ++i) {
            h = keccak256(abi.encode(h, keccak256(abi.encode(assets[i], registry.getPrice(assets[i])))));
        }
    }

    /// @dev Tail of an ABI-encoded dynamic array: everything after the leading offset word.
    function _tail(bytes memory encodedArray) internal pure returns (bytes memory out) {
        out = new bytes(encodedArray.length - 32);
        for (uint256 i = 0; i < out.length; ++i) out[i] = encodedArray[i + 32];
    }

    /// @dev keccak of the 15-field protocol-state tuple. Encoded by hand (15 head words, then the four dynamic arrays in
    ///      field order) because a single `abi.encode` of 15 values exceeds the compiler's stack.
    function _expectedProtocolHash() internal view returns (bytes32) {
        ILiquidityOrchestrator.EpochStateView memory es = lo.getEpochState();
        bytes memory t7 = _tail(abi.encode(config.getAllWhitelistedAssets()));
        bytes memory t8 = _tail(abi.encode(config.getAllTokenDecimals()));
        bytes memory t10 = _tail(abi.encode(config.decommissioningAssets()));
        bytes memory t11 = _tail(abi.encode(lo.getFailedEpochTokens()));

        uint256[15] memory h;
        h[0] = es.activeNettingFeeCoefficient;
        h[1] = es.activeRsFeeCoefficient;
        h[2] = config.maxFulfillBatchSize();
        h[3] = lo.targetBufferRatio();
        h[4] = config.priceAdapterDecimals();
        h[5] = config.strategistIntentDecimals();
        h[6] = lo.actualEpochDuration();
        h[7] = 15 * 32;
        h[8] = h[7] + t7.length;
        h[9] = config.riskFreeRate();
        h[10] = h[8] + t8.length;
        h[11] = h[10] + t10.length;
        h[12] = lo.initialEpochBufferAmount();
        h[13] = lo.bufferAmount();
        h[14] = underlying.balanceOf(address(lo));
        return keccak256(bytes.concat(abi.encodePacked(h), t7, t8, t10, t11));
    }

    /// @dev Queue a deposit of `amount` for `user` in `vault` (system Idle).
    function _queueDeposit(OrionTransparentVault vault, address user, uint256 amount) internal {
        underlying.mint(user, amount);
        hevm.prank(user);
        underlying.approve(address(vault), amount);
        hevm.prank(user);
        (bool ok, ) = address(vault).call(abi.encodeCall(vault.requestDeposit, (amount)));
        assert(ok);
    }
}
