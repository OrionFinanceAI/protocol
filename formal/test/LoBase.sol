// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { FormalBase } from "./FormalBase.sol";
import { ILiquidityOrchestrator } from "../../contracts/interfaces/ILiquidityOrchestrator.sol";
import { IExecutionAdapter } from "../../contracts/interfaces/IExecutionAdapter.sol";
import { MockSP1Verifier } from "../../contracts/test/MockSP1Verifier.sol";
import { MockPriceAdapter } from "../../contracts/test/MockPriceAdapter.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";

/// @notice Execution adapter whose behaviour the proof controls. It models a hostile adapter: it can revert, report
///         any executed amount, and call back into the protocol (reentrancy) while it is being called.
contract FormalExecutionAdapter is IExecutionAdapter {
    bool public fail;
    uint256 public ret;
    address public reenterTarget;
    bytes public reenterData;
    uint256 public calls;

    function configure(bool fail_, uint256 ret_) external {
        fail = fail_;
        ret = ret_;
    }

    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function _hook() internal {
        ++calls;
        if (reenterTarget != address(0)) {
            // The outcome of the reentrant call is irrelevant here: the properties must hold either way.
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, ) = reenterTarget.call(reenterData);
            ok;
        }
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

/// @notice Shared harness for the LiquidityOrchestrator phase-machine proofs (issue #297).
///         Adds to `FormalBase`: an accepting SP1 verifier (an `external:sp1-verifier-sound` model), a third asset
///         (`assetC`) behind a controllable hostile adapter, and helpers that drive the real LO into each phase with
///         concrete setup so that every proof starts from a reachable state and only the interesting inputs are symbolic.
abstract contract LoBase is FormalBase {
    MockUnderlyingAsset internal assetC; // 18 decimals, adapter = hostile
    FormalExecutionAdapter internal hostile;

    uint256 internal constant EPOCH = 1 days;

    function setUp() public virtual {
        _deployProtocol();

        address verifier = address(new MockSP1Verifier());
        hevm.prank(OWNER);
        lo.updateVerifier(verifier);

        assetC = new MockUnderlyingAsset(18);
        hostile = new FormalExecutionAdapter();
        MockPriceAdapter pa = new MockPriceAdapter();
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetC), address(pa), address(hostile));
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

    /// @dev Put `amount` of underlying into the LO buffer through the public entrypoint (Idle only).
    function _fundBuffer(uint256 amount) internal {
        if (amount == 0) return;
        underlying.mint(OWNER, amount);
        hevm.prank(OWNER);
        underlying.approve(address(lo), amount);
        hevm.prank(OWNER);
        lo.depositLiquidity(amount);
    }
}
