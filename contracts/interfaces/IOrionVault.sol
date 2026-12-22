// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "./IOrionConfig.sol";

/// @title IOrionVault
/// @notice Interface for Orion vaults
/// @author Orion Finance
/// @custom:security-contact security@orionfinance.ai
interface IOrionVault is IERC4626 {
    // --------- ERRORS ---------

    /// @notice External synchronous calls are disabled in the current context.
    error SynchronousCallDisabled();

    // --------- EVENTS ---------

    /// @notice A deposit request has been queued for a beneficiary.
    /// @param sender The address credited in the deposit queue and on fulfill.
    /// @param assets The amount of assets being deposited.
    event DepositRequest(address indexed sender, uint256 indexed assets);

    /// @notice A deposit request has been cancelled.
    /// @param user The address of the user whose deposit request was cancelled.
    /// @param amount The amount of assets that were requested for deposit.
    event DepositRequestCancelled(address indexed user, uint256 indexed amount);

    /// @notice A redemption request has been made by a user.
    /// @param sender The address of the user making the redemption request.
    /// @param shares The number of shares being redeemed.
    event RedeemRequest(address indexed sender, uint256 indexed shares);

    /// @notice A redemption request has been cancelled.
    /// @param user The address of the user whose redemption request was cancelled.
    /// @param shares The number of shares that were requested for redemption.
    event RedeemRequestCancelled(address indexed user, uint256 indexed shares);

    /// @notice The strategist has been updated.
    /// @param newStrategist The new strategist address.
    event StrategistUpdated(address indexed newStrategist);

    /// @notice A redemption request has been fulfilled.
    /// @param user The address of the user whose redemption was fulfilled.
    /// @param redeemAmount The amount of assets redeemed by the user.
    /// @param sharesBurned The number of shares burned for the user.
    event Redeem(address indexed user, uint256 indexed redeemAmount, uint256 indexed sharesBurned);

    /// @notice Transfer to the redeemer failed; funds are held in escrow until claimed.
    /// @param user The address of the recipient whose transfer failed.
    /// @param amount The underlying amount that could not be transferred.
    /// @param shares The number of shares that could not be paid out.
    event RedeemUnderlyingEscrowed(address indexed user, uint256 indexed amount, uint256 indexed shares);

    /// @notice A previously failed redemption transfer has been claimed.
    /// @param user The address of the claimer.
    /// @param amount The underlying amount claimed.
    event RedemptionClaimed(address indexed user, uint256 indexed amount);

    /// @notice Fees have been accrued.
    /// @param managementFee The amount of management fees accrued.
    /// @param performanceFee The amount of performance fees accrued.
    event VaultFeesAccrued(uint256 indexed managementFee, uint256 indexed performanceFee);

    /// @notice Fees have been claimed.
    /// @param manager The address of the manager who claimed the fees.
    /// @param feeAmount The amount of fees claimed.
    event VaultFeesClaimed(address indexed manager, uint256 indexed feeAmount);

    /// @notice The deposit access control contract has been updated.
    /// @param newDepositAccessControl The new controller (address(0) = permissionless).
    event DepositAccessControlUpdated(address indexed newDepositAccessControl);

    /// @notice The holder access control contract has been updated.
    /// @param newHolderAccessControl The new controller (address(0) = permissionless).
    event HolderAccessControlUpdated(address indexed newHolderAccessControl);

    /// @notice The transfer access control contract has been updated.
    /// @param newTransferAccessControl The new controller (address(0) = permissionless).
    event TransferAccessControlUpdated(address indexed newTransferAccessControl);

    /// @notice Deposit fulfilled into shares escrowed on the vault because the user may not hold shares.
    /// @param user The address whose shares were escrowed for later claim.
    /// @param assets The underlying amount that was converted into shares.
    /// @param shares The share amount minted to the vault for this user.
    event DepositShareEscrowed(address indexed user, uint256 indexed assets, uint256 indexed shares);

    /// @notice Escrowed vault shares claimed by the user after becoming eligible to hold them.
    /// @param user The address that claimed shares.
    /// @param shares The share amount transferred from the vault to the user.
    event ShareClaimed(address indexed user, uint256 indexed shares);

    // --------- ENUMS AND STRUCTS ---------

    /// @notice Fee type
    enum FeeType {
        ABSOLUTE, // Fee based on the latest return, no hurdles or high water mark (HWM)
        SOFT_HURDLE, // Fee unlocked after hurdle rate is reached
        HARD_HURDLE, // Fee only above a fixed hurdle rate
        HIGH_WATER_MARK, // Fee only on gains above the previous peak
        HURDLE_HWM // Combination of (hard) hurdle rate and HWM
    }

    /// @notice Fee model
    /// @dev This struct is used to define the fee model for the vault
    struct FeeModel {
        /// @notice Fee type
        FeeType feeType;
        /// @notice Performance fee - charged on the performance of the vault
        uint16 performanceFee;
        /// @notice Management fee - charged on the total assets of the vault
        uint16 managementFee;
        /// @notice High watermark for performance fees
        uint256 highWaterMark;
    }

    // --------- GETTERS ---------

    /// @notice Orion config getter
    /// @return The Orion config contract address
    function config() external view returns (IOrionConfig);

    /// @notice Manager getter
    /// @return The manager address
    function manager() external view returns (address);

    /// @notice Strategist getter
    /// @return The strategist address
    function strategist() external view returns (address);

    /// @notice Pending vault fees getter
    /// @return Pending vault fees amount
    function pendingVaultFees() external view returns (uint256);

    /// @notice Returns the active fee model (old during cooldown, new after)
    /// @return The currently active fee model
    function activeFeeModel() external view returns (FeeModel memory);

    // --------- CONFIG FUNCTIONS ---------

    /// @notice Override intent to 100% underlying asset for decommissioning
    /// @dev Can only be called by the OrionConfig contract
    function overrideIntentForDecommissioning() external;

    // --------- LP FUNCTIONS ---------

    /// @notice Submit an asynchronous deposit request.
    /// @dev No share tokens are minted immediately. The specified amount of underlying tokens
    ///      is transferred to the liquidity orchestrator for centralized liquidity management.
    /// @param assets The amount of the underlying asset to deposit.
    function requestDeposit(uint256 assets) external;

    /// @notice Submit an async deposit request on behalf of `beneficiary`.
    /// @param beneficiary The LP whose pending deposit balance and eventual shares are credited.
    /// @param assets The amount of underlying to deposit.
    function requestDepositFor(address beneficiary, uint256 assets) external;

    /// @notice Cancel a previously submitted deposit request.
    /// @dev Allows LPs to withdraw their funds before any share tokens are minted.
    ///      The request must still have enough balance remaining to cover the cancellation.
    ///      Funds are returned from the liquidity orchestrator to the LP.
    /// @param amount The amount of funds to withdraw.
    function cancelDepositRequest(uint256 amount) external;

    /// @notice Submit a redemption request.
    /// @dev No share tokens are burned immediately. The specified amount of share tokens
    ///      is transferred to the vault.
    /// @param shares The amount of the share tokens to withdraw.
    function requestRedeem(uint256 shares) external;

    /// @notice Cancel a previously submitted redemption request.
    /// @dev Allows LPs to recover their share tokens before any burning occurs.
    ///      The request must still have enough shares remaining to cover the cancellation.
    ///      Share tokens are returned from the vault.
    /// @param shares The amount of share tokens to recover.
    function cancelRedeemRequest(uint256 shares) external;

    /// @notice Claim underlying funds from a previously failed redemption transfer.
    /// @dev Called by the user after the transfer blocker / eligibility issue has been resolved.
    function claimUnderlying() external;

    /// @notice Claim vault shares escrowed when deposit fulfillment could not deliver to the user.
    /// @dev Re-checks holder access control. Shares are transferred from this vault to the caller.
    function claimShares() external;

    // --------- MANAGER AND STRATEGIST FUNCTIONS ---------

    /// @notice Update the strategist address
    /// @param newStrategist The new strategist address.
    /// @dev The strategist is responsible for setting allocation logic for the vault's assets.
    ///      This function enables managers to update the strategist.
    ///      Strategist can be a smart contract or an address. It is the FULL responsibility of the manager
    ///      to ensure the strategist is capable of performing its duties.
    function updateStrategist(address newStrategist) external;

    /// @notice Update the fee model parameters
    /// @param mode The calculation mode for fees
    /// @param performanceFee The performance fee
    /// @param managementFee The management fee
    /// @dev The contract enforces no maximum on the rates; the fee-change cooldown is the depositor safeguard.
    function updateFeeModel(uint8 mode, uint16 performanceFee, uint16 managementFee) external;

    /// @notice Claim accrued vault fees
    /// @param amount The amount of vault fees to claim
    function claimVaultFees(uint256 amount) external;

    /// @notice Set deposit access control contract
    /// @param newDepositAccessControl Address of the new access control contract (address(0) = permissionless)
    /// @dev Only callable by vault manager. Non-zero addresses must ERC-165 as
    ///      IOrionDepositAccessControl.
    function setDepositAccessControl(address newDepositAccessControl) external;

    /// @notice Set holder access control contract
    /// @param newHolderAccessControl Address of the new access control contract (address(0) = permissionless)
    /// @dev Only callable by vault manager. Non-zero addresses must ERC-165 as
    ///      IOrionHolderAccessControl.
    function setHolderAccessControl(address newHolderAccessControl) external;

    /// @notice Set transfer access control contract
    /// @param newTransferAccessControl Address of the new access control contract (address(0) = permissionless)
    /// @dev Only callable by vault manager. Non-zero addresses must ERC-165 as
    ///      IOrionTransferAccessControl.
    function setTransferAccessControl(address newTransferAccessControl) external;

    // --------- LIQUIDITY ORCHESTRATOR FUNCTIONS ---------

    /// @notice Get total pending deposit amount across all users
    /// @param fulfillBatchSize The maximum number of requests to process per fulfill call
    /// @return Total pending deposits denominated in underlying asset units (e.g., USDC, ETH)
    /// @dev This returns asset amounts, not share amounts
    function pendingDeposit(uint256 fulfillBatchSize) external view returns (uint256);

    /// @notice Get total pending redemption shares across all users
    /// @param fulfillBatchSize The maximum number of requests to process per fulfill call
    /// @return Total pending redemptions denominated in vault share units
    /// @dev This returns share amounts, not underlying asset amounts
    function pendingRedeem(uint256 fulfillBatchSize) external view returns (uint256);

    /// @notice Get the number of pending deposit queue entries.
    /// @return The number of unique users with non-zero pending deposit requests.
    function pendingDepositCount() external view returns (uint256);

    /// @notice Pending deposit assets queued for `account`
    /// @param account The address to query
    /// @return amount Underlying asset units in the deposit request queue for this account (0 if none)
    function pendingDepositOf(address account) external view returns (uint256 amount);

    /// @notice Get the number of pending redeem queue entries.
    /// @return The number of unique users with non-zero pending redeem requests.
    function pendingRedeemCount() external view returns (uint256);

    /// @notice Get the list of pending redeem entries (users and shares) for the next fulfill batch
    /// @param fulfillBatchSize The maximum number of requests to consider
    /// @return users Addresses with pending redeem requests in batch order
    /// @return shares Share amounts per user (same index as users)
    /// @dev This function enables per-request conversion,
    ///      ensuring exact rounding behaviour for state transition.
    function pendingRedeemBatch(
        uint256 fulfillBatchSize
    ) external view returns (address[] memory users, uint256[] memory shares);

    /// @notice Total underlying assets owed to users whose redemption transfer failed
    /// @return total Sum of all pending underlying claims across all users
    function totalPendingUnderlyingClaims() external view returns (uint256 total);

    /// @notice Underlying escrowed for `account` from a failed redemption payout.
    /// @param account The address to query.
    /// @return amount Underlying asset units held in vault escrow for this account.
    function pendingUnderlyingClaim(address account) external view returns (uint256 amount);

    /// @notice Total vault shares escrowed for users who could not receive them at deposit fulfill.
    /// @return total Sum of all pending share claims across all users
    function totalPendingShareClaims() external view returns (uint256 total);

    /// @notice Shares escrowed for `account` from a deposit fulfill that could not deliver to the user.
    /// @param account The address to query.
    /// @return amount Vault share units held by this vault for later claim by this account.
    function pendingShareClaim(address account) external view returns (uint256 amount);

    /// @notice Process all pending deposit requests and mint shares to depositors
    /// @param depositTotalAssets The total assets associated with the deposit requests
    function fulfillDeposit(uint256 depositTotalAssets) external;

    /// @notice Process all pending redemption requests and burn shares from redeemers
    /// @param redeemTotalAssets The total assets associated with the redemption requests
    function fulfillRedeem(uint256 redeemTotalAssets) external;

    /// @notice Accrue vault fees for a specific epoch
    /// @param managementFee The amount of management fees to accrue in underlying asset units
    /// @param performanceFee The amount of performance fees to accrue in underlying asset units
    function accrueVaultFees(uint256 managementFee, uint256 performanceFee) external;
}
