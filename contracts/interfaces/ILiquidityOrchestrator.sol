// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import "./IExecutionAdapter.sol";
import "./IOrionVault.sol";

/// @title ILiquidityOrchestrator
/// @notice Interface for the liquidity orchestrator
/// @author Orion Finance
/// @custom:security-contact security@orionfinance.ai
interface ILiquidityOrchestrator {
    /// @notice Upkeep phase enum for liquidity orchestration
    enum LiquidityUpkeepPhase {
        Idle,
        StateCommitment,
        SellingLeg,
        BuyingLeg,
        ProcessVaultOperations
    }

    struct PublicValuesStruct {
        /// @notice Input state commitments
        bytes32 inputCommitment;
        /// @notice Output state commitments
        bytes32 outputCommitment;
    }

    struct StatesStruct {
        VaultState[] vaults;
        SellLegOrders sellLeg;
        BuyLegOrders buyLeg;
        int256 bufferVariation;
        uint256 epochProtocolFees;
        uint256 nettedRebalanceVolumeUnderlying;
    }

    struct VaultState {
        bool processRedeem;
        uint256 totalAssetsForRedeem;
        uint256 totalAssetsForDeposit;
        uint256 finalTotalAssets;
        uint256 managementFee;
        uint256 performanceFee;
        address[] tokens;
        uint256[] shares;
        bytes portfolioCiphertext;
    }

    struct SellLegOrders {
        address[] sellingTokens;
        uint256[] sellingAmounts;
        uint256[] sellingEstimatedUnderlyingAmounts;
    }

    struct BuyLegOrders {
        address[] buyingTokens;
        uint256[] buyingAmounts;
        uint256[] buyingEstimatedUnderlyingAmounts;
    }

    /// @notice Returns the current upkeep phase
    /// @return The current LiquidityUpkeepPhase
    function currentPhase() external view returns (LiquidityUpkeepPhase);

    /// @notice Returns how many leg slots were already processed in the active minibatch window
    /// @return Leg slots completed since `currentMinibatchIndex` was set
    function completedInCurrentMinibatch() external view returns (uint16);

    /// @notice Returns the target buffer ratio
    /// @return The target buffer ratio
    function targetBufferRatio() external view returns (uint256);

    /// @notice Returns the slippage tolerance
    /// @return The slippage tolerance
    function slippageTolerance() external view returns (uint256);

    /// @notice Returns the current buffer amount
    /// @return The current buffer amount
    function bufferAmount() external view returns (uint256);

    /// @notice Returns the epoch-start buffer snapshot used as deterministic proof input anchor
    /// @return The initial epoch buffer amount
    function initialEpochBufferAmount() external view returns (uint256);

    /// @notice Returns the pending protocol fees
    /// @return The pending protocol fees
    function pendingProtocolFees() external view returns (uint256);

    /// @notice Returns the configured minimum Idle spacing before a new epoch may start
    /// @return The epoch duration in seconds (keeper gate only; not the fee clock)
    function epochDuration() external view returns (uint32);

    /// @notice Returns the timestamp of the last epoch start
    /// @return The last epoch start timestamp
    function lastEpochStartTimestamp() external view returns (uint256);

    /// @notice Returns the measured duration frozen at the current epoch start for fee / proof inputs
    /// @return Elapsed seconds between the previous and current epoch start
    function actualEpochDuration() external view returns (uint256);

    /// @notice Updates the epoch duration
    /// @param newEpochDuration The new epoch duration in seconds
    function updateEpochDuration(uint32 newEpochDuration) external;

    /// @notice Struct representing the full epoch state view
    /// @dev This struct contains all epoch state data in a returnable format
    struct EpochStateView {
        /// @notice Vaults in the current epoch (transparent first, then encrypted)
        address[] vaultsEpoch;
        /// @notice Active netting fee coefficient for current epoch
        uint16 activeNettingFeeCoefficient;
        /// @notice Active revenue share fee coefficient for current epoch
        uint16 activeRsFeeCoefficient;
        /// @notice Active fee models for vaults in current epoch
        IOrionVault.FeeModel[] vaultFeeModels;
        /// @notice Epoch state commitment
        bytes32 epochStateCommitment;
    }

    /// @notice Returns the full epoch state
    /// @dev Returns all epoch state data in a single struct. Use this instead of individual getters.
    /// @return The complete epoch state view
    function getEpochState() external view returns (EpochStateView memory);

    /// @notice Returns tokens that failed during the current epoch's sell/buy execution
    /// @return List of token addresses that failed
    function getFailedEpochTokens() external view returns (address[] memory);

    /// @notice Gets asset prices for the epoch
    /// @param assets Array of asset addresses
    /// @return assetPrices Array of asset prices
    function getAssetPrices(address[] memory assets) external view returns (uint256[] memory assetPrices);

    /// @notice Updates the execution minibatch size
    /// @param _executionMinibatchSize The new execution minibatch size
    function updateExecutionMinibatchSize(uint8 _executionMinibatchSize) external;

    /// @notice Updates the minibatch size for fulfill deposit and redeem processing
    /// @param _minibatchSize The new minibatch size
    function updateMinibatchSize(uint8 _minibatchSize) external;

    /// @notice Updates the number of vault leaves folded per StateCommitment upkeep step.
    /// @param _commitmentMinibatchSize The new commitment minibatch size
    function updateCommitmentMinibatchSize(uint8 _commitmentMinibatchSize) external;

    /// @notice Updates the Chainlink Automation Registry address
    /// @param newAutomationRegistry The new automation registry address
    function updateAutomationRegistry(address newAutomationRegistry) external;

    /// @notice Updates the verifier contract address
    /// @dev Callable mid-epoch for maintenance. The owner must coordinate with the zk-orchestrator so
    ///      proofs submitted after this change are verified by the new contract.
    /// @param newVerifier The address of the new verifier contract
    function updateVerifier(address newVerifier) external;

    /// @notice Updates the internal state orchestrator verification key
    /// @dev Callable mid-epoch for maintenance. Reverts with InvalidArguments if newvKey is bytes32(0).
    ///      The owner must coordinate with the zk-orchestrator so proofs submitted after this change
    ///      match the new verification key and current epoch commitments.
    /// @param newvKey The new verification key
    function updateVKey(bytes32 newvKey) external;

    /// @notice Sets the target buffer ratio
    /// @param _targetBufferRatio The new target buffer ratio
    function setTargetBufferRatio(uint256 _targetBufferRatio) external;

    /// @notice Sets the slippage tolerance
    /// @param _slippageTolerance The new slippage tolerance in basis points (at most 10_000)
    /// @dev Owner only. Deliberately not Idle-gated and not part of the epoch state commitment: the tolerance is read
    ///      live when each sell or buy is executed, so a change takes effect for the entries of the current epoch that
    ///      have not been executed yet. Entries that already executed or already failed are unaffected.
    function setSlippageTolerance(uint256 _slippageTolerance) external;

    /// @notice Claim protocol fees with specified amount
    /// @dev Called by the Owner to claim a specific amount of protocol fees
    /// @param amount The amount of protocol fees to claim
    function claimProtocolFees(uint256 amount) external;

    /// @notice Register or replace the execution adapter for an asset.
    /// @param asset The address of the asset.
    /// @param adapter The execution adapter for the asset.
    /// @dev Can only be called by the Orion Config contract.
    function setExecutionAdapter(address asset, IExecutionAdapter adapter) external;

    /// @notice Returns the execution adapter for a given asset
    /// @param asset The address of the asset
    /// @return The execution adapter for the asset
    function executionAdapterOf(address asset) external view returns (IExecutionAdapter);

    /// @notice Return deposit funds to a user who cancelled their deposit request
    /// @dev Called by vault contracts when users cancel deposit requests
    /// @param user The user to return funds to
    /// @param amount The amount to return
    function returnDepositFunds(address user, uint256 amount) external;

    /// @notice Transfer pending fees to manager
    /// @dev Called by vault contracts when managers claim their fees
    /// @param amount The amount of fees to transfer
    function transferVaultFees(uint256 amount) external;

    /// @notice Transfer redemption funds to a user after shares are burned
    /// @dev Called by vault contracts when processing redemption requests
    /// @param user The user to transfer funds to
    /// @param amount The amount of underlying assets to transfer
    function transferRedemptionFunds(address user, uint256 amount) external;

    /// @notice Deposits underlying assets to the liquidity orchestrator buffer
    /// @dev Increases the buffer amount by the deposited amount.
    /// @param amount The amount of underlying assets to deposit
    function depositLiquidity(uint256 amount) external;

    /// @notice Withdraws underlying assets from the liquidity orchestrator buffer
    /// @dev Can only be called by the owner. Decreases the buffer amount by the withdrawn amount.
    ///      Includes safety checks to prevent predatory withdrawals that could break protocol operations.
    /// @param amount The amount of underlying assets to withdraw
    function withdrawLiquidity(uint256 amount) external;

    /// @notice Synchronous redemption for decommissioned vaults
    /// @dev Called by vault contracts to process synchronous redemptions for LPs with share tokens
    /// @param assets The amount of underlying assets to withdraw
    /// @param receiver The address to receive the underlying assets
    function withdraw(uint256 assets, address receiver) external;

    /// @notice Pauses protocol operations for the orchestrator
    /// @dev Can only be called by guardian or owner for emergency situations
    function pause() external;

    /// @notice Unpauses protocol operations for the orchestrator
    /// @dev Can only be called by owner after resolving emergency
    ///      (not guardian: requires owner approval to resume)
    function unpause() external;

    /// @notice Checks if upkeep is needed
    /// @return upkeepNeeded Whether upkeep is needed
    /// @dev the API is inspired but different from the Chainlink Automation interface.
    function checkUpkeep() external view returns (bool upkeepNeeded);

    /// @notice Performs the upkeep
    /// @param _publicValues Encoded PublicValuesStruct containing input and output commitments
    /// @param proofBytes The zk-proof bytes
    /// @param statesBytes Encoded StatesStruct containing state transition payload.
    /// @dev the API is inspired but different from the Chainlink Automation interface.
    function performUpkeep(
        bytes calldata _publicValues,
        bytes calldata proofBytes,
        bytes calldata statesBytes
    ) external;
}
