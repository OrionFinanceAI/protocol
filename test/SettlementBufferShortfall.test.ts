/**
 * The BuyingLeg -> ProcessVaultOperations settlement against a realised sell shortfall (#311, protocol/LO-23).
 * A sell inside the slippage tolerance that delivers less than its estimate adds a negative delta to the epoch. The
 * settlement subtracts it from bufferAmount; if the buffer is smaller the call reverts and the epoch stays in
 * BuyingLeg (depositLiquidity is Idle-only). depositLiquidity is accepted in every phase, so the buffer can be topped up to unblock it.
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { ControllableExecutionAdapter, MockUnderlyingAsset } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

describe("Settlement vs. realised sell shortfall (LO-23)", function () {
  let f: EpochFixture;
  let token: MockUnderlyingAsset;

  const ESTIMATE = 1_000_000n;
  const SHORTFALL = 10_000n; // the sell delivers 1% less than estimated

  before(async function () {
    await resetNetwork();
  });

  async function setup(buffer: bigint) {
    f = await deployEpochFixture();
    token = (await (
      await ethers.getContractFactory("MockUnderlyingAsset")
    ).deploy(18)) as unknown as MockUnderlyingAsset;
    const adapter = (await (
      await ethers.getContractFactory("ControllableExecutionAdapter")
    ).deploy(await f.underlying.getAddress())) as unknown as ControllableExecutionAdapter;
    await adapter.setSellReturn(ESTIMATE - SHORTFALL);
    await f.config.addWhitelistedAsset(
      await token.getAddress(),
      await f.priceAdapter.getAddress(),
      await adapter.getAddress(),
    );
    await f.createVault();
    await f.lo.setSlippageTolerance(100); // 1%: the shortfall is accepted
    if (buffer > 0n) {
      await f.underlying.mint(f.owner.address, buffer);
      await f.underlying.connect(f.owner).approve(await f.lo.getAddress(), buffer);
      await f.lo.connect(f.owner).depositLiquidity(buffer);
    }
    await f.startEpochAndSeal();
    await f.perform(
      await f.committedPayload({
        vaults: [emptyVaultState()],
        sellLeg: {
          sellingTokens: [await token.getAddress()],
          sellingAmounts: [1n],
          sellingEstimatedUnderlyingAmounts: [ESTIMATE],
        },
      }),
    );
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([]); // the shortfall sell was accepted
  }

  async function topUp(amount: bigint) {
    await f.underlying.mint(f.owner.address, amount);
    await f.underlying.connect(f.owner).approve(await f.lo.getAddress(), amount);
    return f.lo.connect(f.owner).depositLiquidity(amount);
  }

  it("a buffer smaller than the shortfall makes the settlement revert", async function () {
    this.timeout(120_000);
    await setup(SHORTFALL - 1n);
    const payload = await f.committedPayload();
    await expect(f.perform(payload)).to.be.revert(ethers);
    await expect(f.perform(payload)).to.be.revert(ethers); // same call, same result
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
  });

  it("depositLiquidity unblocks the settlement and the epoch completes", async function () {
    this.timeout(120_000);
    await setup(SHORTFALL - 1n);
    const payload = await f.committedPayload();
    await expect(f.perform(payload)).to.be.revert(ethers);

    await expect(topUp(1n)).to.emit(f.lo, "LiquidityDeposited").withArgs(f.owner.address, 1n);
    expect(await f.lo.bufferAmount()).to.equal(SHORTFALL);
    await f.perform(payload);
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
    expect(await f.lo.bufferAmount()).to.equal(0n);
  });

  it("depositLiquidity is accepted in every phase and does not touch the stored epoch commitment", async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    await f.createVault();
    await f.underlying.mint(f.owner.address, 10n);
    await f.underlying.connect(f.owner).approve(await f.lo.getAddress(), 10n);
    const lo = f.lo.connect(f.owner);

    await lo.depositLiquidity(1n); // Idle
    await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
    await f.perform(); // StateCommitment
    expect(await f.lo.currentPhase()).to.equal(PHASE.StateCommitment);
    await lo.depositLiquidity(1n); // StateCommitment
    await f.perform(); // seal -> SellingLeg
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);

    await expect(lo.depositLiquidity(0n)).to.be.revertedWithCustomError(f.lo, "AmountMustBeGreaterThanZero");
    const sealed = (await f.lo.getEpochState()).epochStateCommitment;
    await lo.depositLiquidity(1n); // SellingLeg
    expect((await f.lo.getEpochState()).epochStateCommitment).to.equal(sealed); // deposits are not re-committed
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    await lo.depositLiquidity(1n); // BuyingLeg
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
    await lo.depositLiquidity(1n); // ProcessVaultOperations
    expect(await f.lo.bufferAmount()).to.equal(5n);
  });

  it("control: a buffer covering the shortfall settles and the epoch proceeds", async function () {
    this.timeout(120_000);
    await setup(SHORTFALL);
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
    expect(await f.lo.bufferAmount()).to.equal(0n);
  });
});
