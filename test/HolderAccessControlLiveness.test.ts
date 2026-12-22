/**
 * Liveness of epoch processing against a misbehaving manager-configured holder access-control contract (#306,
 * catalogue property protocol/VLT-17). ERC-165 support is only checked when the contract is set, so it can later
 * revert or loop; the hostile behaviours are simulated by overwriting the contract's code.
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { MockAccessControl, OrionTransparentVault } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

const ALWAYS_REVERT = "0x5f5ffd"; // PUSH0 PUSH0 REVERT
const INFINITE_LOOP = "0x5b5f56"; // JUMPDEST PUSH0 JUMP

describe("Holder access-control liveness (#306)", function () {
  let f: EpochFixture;
  let acl: MockAccessControl;
  let vault: OrionTransparentVault;

  const DEPOSIT = 1_000_000n; // 1 USDC (6 decimals)

  /** Idle -> StateCommitment -> SellingLeg -> BuyingLeg -> ProcessVaultOperations (empty legs, one vault). */
  async function driveToVaultOperations() {
    await f.startEpochAndSeal();
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
  }

  async function settle() {
    await f.perform(await f.committedPayload({ vaults: [{ ...emptyVaultState(), finalTotalAssets: DEPOSIT }] }));
  }

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    acl = (await (await ethers.getContractFactory("MockAccessControl")).deploy()) as unknown as MockAccessControl;
    await acl.setHolderAllowed(f.user.address, true);
    await acl.setDepositAllowed(f.user.address, true);
    vault = await f.createVault(await acl.getAddress());

    await f.underlying.mint(f.user.address, DEPOSIT);
    await f.underlying.connect(f.user).approve(await vault.getAddress(), DEPOSIT);
    await vault.connect(f.user).requestDeposit(DEPOSIT);
  });

  it("control: with a well-behaved holder ACL the epoch completes and the user is minted shares", async function () {
    await driveToVaultOperations();
    await settle();
    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.balanceOf(f.user.address)).to.be.gt(0n);
  });

  it("a holder ACL that returns false escrows the shares (unchanged behaviour)", async function () {
    await driveToVaultOperations();
    await acl.setHolderAllowed(f.user.address, false);
    await settle();
    expect(await vault.balanceOf(f.user.address)).to.equal(0n);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("a reverting holder ACL does not block the epoch: the deposit is escrowed as a share claim", async function () {
    await driveToVaultOperations();
    await networkHelpers.setCode(await acl.getAddress(), ALWAYS_REVERT);

    await settle();

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.balanceOf(f.user.address)).to.equal(0n);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("a gas-burning holder ACL does not block the epoch either", async function () {
    await driveToVaultOperations();
    await networkHelpers.setCode(await acl.getAddress(), INFINITE_LOOP);

    await settle();

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("escrowed shares are not lost: once the ACL works again the user claims them", async function () {
    await driveToVaultOperations();
    const code = await ethers.provider.getCode(await acl.getAddress());
    await networkHelpers.setCode(await acl.getAddress(), ALWAYS_REVERT);
    await settle();
    const escrowed = await vault.pendingShareClaim(f.user.address);
    expect(escrowed).to.be.gt(0n);

    await expect(vault.connect(f.user).claimShares()).to.be.rejected; // still broken: only this user is affected
    await networkHelpers.setCode(await acl.getAddress(), code);
    await vault.connect(f.user).claimShares();

    expect(await vault.balanceOf(f.user.address)).to.equal(escrowed);
    expect(await vault.pendingShareClaim(f.user.address)).to.equal(0n);
  });
});
