/**
 * Liveness of epoch processing against a misbehaving manager-configured holder access-control contract (#306,
 * catalogue property protocol/VLT-17). ERC-165 support is only checked when the contract is set, so it can later revert.
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { MockRevertingHolderAccessControl, OrionTransparentVault } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

describe("Holder access-control liveness (#306)", function () {
  let f: EpochFixture;
  let acl: MockRevertingHolderAccessControl;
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

  const pvoVaultState = () => ({ ...emptyVaultState(), finalTotalAssets: DEPOSIT });

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    acl = (await (
      await ethers.getContractFactory("MockRevertingHolderAccessControl")
    ).deploy()) as unknown as MockRevertingHolderAccessControl;
    vault = await f.createVault(await acl.getAddress());

    await f.underlying.mint(f.user.address, DEPOSIT);
    await f.underlying.connect(f.user).approve(await vault.getAddress(), DEPOSIT);
    await vault.connect(f.user).requestDeposit(DEPOSIT);
  });

  it("control: with a well-behaved holder ACL the epoch completes and the user is minted shares", async function () {
    await driveToVaultOperations();
    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));
    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.balanceOf(f.user.address)).to.be.gt(0n);
  });

  it("a reverting holder ACL does not block the epoch: the deposit is escrowed as a share claim", async function () {
    await driveToVaultOperations();
    await acl.setShouldRevert(true);

    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.balanceOf(f.user.address)).to.equal(0n);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("a gas-burning holder ACL does not block the epoch either", async function () {
    await driveToVaultOperations();
    await acl.setShouldBurnGas(true);

    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("a malformed (two-word) return is treated as not allowed instead of blocking", async function () {
    await driveToVaultOperations();
    await acl.setShouldReturnWide(true);

    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("a holder ACL that lost its code is treated as not allowed instead of blocking", async function () {
    await driveToVaultOperations();
    await networkHelpers.setCode(await acl.getAddress(), "0x");

    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));

    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("escrowed shares are not lost: once the ACL recovers and allows the holder, the user claims them", async function () {
    await driveToVaultOperations();
    await acl.setShouldRevert(true);
    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));
    const escrowed = await vault.pendingShareClaim(f.user.address);
    expect(escrowed).to.be.gt(0n);

    await expect(vault.connect(f.user).claimShares()).to.be.rejected; // ACL still reverting: only this user is affected
    await acl.setShouldRevert(false);
    await vault.connect(f.user).claimShares();

    expect(await vault.balanceOf(f.user.address)).to.equal(escrowed);
    expect(await vault.pendingShareClaim(f.user.address)).to.equal(0n);
  });

  it("a ACL that returns false still escrows (unchanged behaviour)", async function () {
    await driveToVaultOperations();
    await acl.setAllowAll(false);

    await f.perform(await f.committedPayload({ vaults: [pvoVaultState()] }));

    expect(await vault.balanceOf(f.user.address)).to.equal(0n);
    expect(await vault.pendingShareClaim(f.user.address)).to.be.gt(0n);
  });

  it("sweeping the gas limit never escrows a well-behaved holder (settlement reverts or mints)", async function () {
    await driveToVaultOperations();
    await acl.setGasToBurn(90_000); // costly but within the cap: this is where a missing gas guard would misclassify
    const payload = await f.committedPayload({ vaults: [pvoVaultState()] });
    const snapshot = await networkHelpers.takeSnapshot();
    let minted = 0;
    let reverted = 0;
    for (let gasLimit = 150_000; gasLimit <= 600_000; gasLimit += 5_000) {
      try {
        await f.lo
          .connect(f.automation)
          .performUpkeep(payload.publicValues, payload.proofBytes, payload.statesBytes, { gasLimit });
      } catch {
        reverted++;
        await snapshot.restore();
        continue;
      }
      expect(await vault.pendingShareClaim(f.user.address), `escrowed at gasLimit=${gasLimit}`).to.equal(0n);
      expect(await vault.balanceOf(f.user.address)).to.be.gt(0n);
      minted++;
      await snapshot.restore();
    }
    expect(reverted).to.be.gt(0);
    expect(minted).to.be.gt(0);
  });
});
