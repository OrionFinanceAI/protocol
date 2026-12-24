/**
 * Price feed failures at epoch start (#318). A failing feed for one asset must not stop the epoch: the stored price is
 * used and `StalePriceUsed` is emitted. Every whitelisted asset has a stored price from the moment it is whitelisted
 * (seeded by OrionConfig).
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { ControllableExecutionAdapter, MockUnderlyingAsset } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

const PRICE_B = 2n * 10n ** 14n; // 2.0 at 14 decimals
const PRICE_B_LIVE = 3n * 10n ** 14n;

describe("Stale price fallback at epoch start (#318)", function () {
  let f: EpochFixture;
  let tokenB: MockUnderlyingAsset;
  let adapterB: ControllableExecutionAdapter;
  let b: string;

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    tokenB = (await (
      await ethers.getContractFactory("MockUnderlyingAsset")
    ).deploy(18)) as unknown as MockUnderlyingAsset;
    adapterB = (await (
      await ethers.getContractFactory("ControllableExecutionAdapter")
    ).deploy(await f.underlying.getAddress())) as unknown as ControllableExecutionAdapter;
    await adapterB.setSellReturn(1_000_000n);
    b = await tokenB.getAddress();
    await f.priceAdapter.setMockPrice(b, PRICE_B);
    await f.config.addWhitelistedAsset(b, await f.priceAdapter.getAddress(), await adapterB.getAddress());
    await f.createVault();
  });

  async function storedPrice(asset: string): Promise<bigint> {
    return (await f.lo.getAssetPrices([asset]))[0];
  }

  /** Drives the epoch from Idle to Idle with empty vault states (one vault, one vault per minibatch). */
  async function runEpochToIdle(sellB = false) {
    await f.startEpochAndSeal();
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
    const sellLeg = sellB
      ? { sellingTokens: [b], sellingAmounts: [1n], sellingEstimatedUnderlyingAmounts: [1_000_000n] }
      : undefined;
    await f.perform(await f.committedPayload({ vaults: [emptyVaultState()], sellLeg }));
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    await f.perform(await f.committedPayload({ vaults: [emptyVaultState()] }));
    expect(await f.lo.currentPhase()).to.equal(PHASE.ProcessVaultOperations);
    await f.perform(await f.committedPayload({ vaults: [emptyVaultState()] }));
    expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
  }

  describe("seeding at whitelisting", function () {
    it("stores the registry price when the asset is whitelisted", async function () {
      expect(await storedPrice(b)).to.equal(PRICE_B);
    });

    it("replacing the adapter refreshes the stored price", async function () {
      const second = await (await ethers.getContractFactory("MockPriceAdapter")).deploy();
      await second.setMockPrice(b, PRICE_B_LIVE);
      await f.config.addWhitelistedAsset(b, await second.getAddress(), await adapterB.getAddress());
      expect(await storedPrice(b)).to.equal(PRICE_B_LIVE);
    });

    it("reverts when the feed cannot quote: adapter revert", async function () {
      const c = (await (
        await ethers.getContractFactory("MockUnderlyingAsset")
      ).deploy(18)) as unknown as MockUnderlyingAsset;
      await f.priceAdapter.setForceRevert(await c.getAddress(), true);
      await expect(
        f.config.addWhitelistedAsset(
          await c.getAddress(),
          await f.priceAdapter.getAddress(),
          await adapterB.getAddress(),
        ),
      ).to.be.revertedWith("MockPriceAdapter: feed down");
      expect(await f.config.isWhitelisted(await c.getAddress())).to.equal(false);
    });

    it("reverts when the feed cannot quote: zero price", async function () {
      const c = (await (
        await ethers.getContractFactory("MockUnderlyingAsset")
      ).deploy(18)) as unknown as MockUnderlyingAsset;
      await f.priceAdapter.setForceZeroPrice(await c.getAddress(), true);
      const registry = await ethers.getContractAt("PriceAdapterRegistry", await f.config.priceAdapterRegistry());
      await expect(
        f.config.addWhitelistedAsset(
          await c.getAddress(),
          await f.priceAdapter.getAddress(),
          await adapterB.getAddress(),
        ),
      ).to.be.revertedWithCustomError(registry, "PriceMustBeGreaterThanZero");
    });

    it("only OrionConfig can seed a price", async function () {
      for (const signer of [f.owner, f.automation, f.user, f.manager]) {
        await expect(f.lo.connect(signer).seedPrice(b)).to.be.revertedWithCustomError(f.lo, "NotAuthorized");
      }
    });
  });

  describe("epoch start with a failing feed", function () {
    it("first epoch after whitelisting: falls back to the seeded price, emits StalePriceUsed, commits it, completes", async function () {
      await f.priceAdapter.setForceRevert(b, true);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      const assets = await f.config.getAllWhitelistedAssets();
      const tx = f.perform();
      await expect(tx).to.emit(f.lo, "StalePriceUsed").withArgs(b, PRICE_B);
      const receipt = await (await tx).wait();
      const start = receipt!.logs
        .map((l) => {
          try {
            return f.lo.interface.parseLog(l);
          } catch {
            return null;
          }
        })
        .find((p) => p?.name === "EpochStart")!;
      expect(start.args.assets).to.deep.equal(assets);
      expect(start.args.prices[assets.indexOf(b)]).to.equal(PRICE_B);
      expect(await storedPrice(b)).to.equal(PRICE_B);

      // Finish the epoch from StateCommitment: the sealed commitment is built from the same price.
      await f.perform();
      expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
      await f.perform(await f.committedPayload({ vaults: [emptyVaultState()] }));
      await f.perform(await f.committedPayload({ vaults: [emptyVaultState()] }));
      await f.perform(await f.committedPayload({ vaults: [emptyVaultState()] }));
      expect(await f.lo.currentPhase()).to.equal(PHASE.Idle);
    });

    it("a feed returning zero is handled the same way", async function () {
      await f.priceAdapter.setForceZeroPrice(b, true);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      await expect(f.perform()).to.emit(f.lo, "StalePriceUsed").withArgs(b, PRICE_B);
      expect(await f.lo.currentPhase()).to.equal(PHASE.StateCommitment);
    });

    it("an asset that is not part of any leg: the epoch completes", async function () {
      await f.priceAdapter.setForceRevert(b, true);
      await runEpochToIdle(false);
    });

    it("an asset that is held and sold in the epoch: the epoch completes", async function () {
      await tokenB.mint(await f.lo.getAddress(), 1n);
      await f.priceAdapter.setForceRevert(b, true);
      await runEpochToIdle(true);
      expect(await f.lo.getFailedEpochTokens()).to.deep.equal([]);
    });

    it("emits StalePriceUsed in every epoch that uses a stored price, with the same price", async function () {
      await f.priceAdapter.setForceRevert(b, true);
      await runEpochToIdle(false);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      await expect(f.perform()).to.emit(f.lo, "StalePriceUsed").withArgs(b, PRICE_B);
    });

    it("a healthy feed emits no StalePriceUsed and the live price is stored", async function () {
      await f.priceAdapter.setMockPrice(b, PRICE_B_LIVE);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      await expect(f.perform()).to.not.emit(f.lo, "StalePriceUsed");
      expect(await storedPrice(b)).to.equal(PRICE_B_LIVE);
    });

    it("after the feed recovers the next epoch uses the live price", async function () {
      await f.priceAdapter.setForceRevert(b, true);
      await runEpochToIdle(false);
      expect(await storedPrice(b)).to.equal(PRICE_B);

      await f.priceAdapter.setForceRevert(b, false);
      await f.priceAdapter.setMockPrice(b, PRICE_B_LIVE);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      await expect(f.perform()).to.not.emit(f.lo, "StalePriceUsed");
      expect(await storedPrice(b)).to.equal(PRICE_B_LIVE);
    });

    it("the last live price is kept when the feed fails after one live epoch", async function () {
      await f.priceAdapter.setMockPrice(b, PRICE_B_LIVE);
      await runEpochToIdle(false);
      await f.priceAdapter.setForceRevert(b, true);
      await networkHelpers.time.increase(Number(await f.lo.epochDuration()) + 1);
      await expect(f.perform()).to.emit(f.lo, "StalePriceUsed").withArgs(b, PRICE_B_LIVE);
    });
  });
});
