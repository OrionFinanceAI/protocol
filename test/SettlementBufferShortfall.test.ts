/**
 * Characterisation of the BuyingLeg -> ProcessVaultOperations settlement (catalogue property protocol/LO-23, violated).
 * A sell inside the slippage tolerance that delivers less than its estimate adds a negative delta to the epoch. The
 * settlement subtracts it from bufferAmount; if the buffer is smaller the call reverts, the epoch stays in BuyingLeg
 * and the buffer cannot be topped up (depositLiquidity is Idle-only). These tests pin that behaviour.
 */
import { expect } from "chai";
import { ethers } from "./helpers/hh";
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

  it("a buffer smaller than the shortfall makes the settlement revert: the epoch is stuck in BuyingLeg", async function () {
    this.timeout(120_000);
    await setup(SHORTFALL - 1n);
    const payload = await f.committedPayload();
    await expect(f.perform(payload)).to.be.revert(ethers);
    await expect(f.perform(payload)).to.be.revert(ethers); // same call, same result
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    await expect(f.lo.connect(f.owner).depositLiquidity(1n)).to.be.revertedWithCustomError(f.lo, "SystemNotIdle");
  });

  it("control: a buffer covering the shortfall settles and the epoch proceeds", async function () {
    this.timeout(120_000);
    await setup(SHORTFALL);
    await f.perform(await f.committedPayload());
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
    expect(await f.lo.bufferAmount()).to.equal(0n);
  });
});
