/**
 * Leg resume cursor (#308). After a failed entry the LO resumes at `completedInCurrentMinibatch` without re-checking
 * the executed prefix, so it relies on the proven program keeping the prefix stable across proofs
 * (catalogue assumption `external:sp1-guest-leg-order-stable`, rows LO-12 and LO-21). Decision on #308: document the
 * assumption, no on-chain check. These tests pin both sides of that contract.
 */
import { expect } from "chai";
import { ethers } from "./helpers/hh";
import type { ControllableExecutionAdapter, MockUnderlyingAsset } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

describe("Leg resume cursor and the stable-order assumption (#308)", function () {
  let f: EpochFixture;
  const tokens: MockUnderlyingAsset[] = [];
  const adapters: ControllableExecutionAdapter[] = [];
  const A = 0;
  const B = 1;
  const C = 2;

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    tokens.length = 0;
    adapters.length = 0;
    for (let i = 0; i < 3; i++) {
      const token = (await (
        await ethers.getContractFactory("MockUnderlyingAsset")
      ).deploy(18)) as unknown as MockUnderlyingAsset;
      const adapter = (await (
        await ethers.getContractFactory("ControllableExecutionAdapter")
      ).deploy(await f.underlying.getAddress())) as unknown as ControllableExecutionAdapter;
      await adapter.setSellReturn(1_000_000n);
      await f.config.addWhitelistedAsset(
        await token.getAddress(),
        await f.priceAdapter.getAddress(),
        await adapter.getAddress(),
      );
      tokens.push(token);
      adapters.push(adapter);
    }
    await f.createVault();
    await f.lo.updateExecutionMinibatchSize(2);
  });

  async function legPayload(order: number[]) {
    return f.committedPayload({
      vaults: [emptyVaultState()],
      sellLeg: {
        sellingTokens: await Promise.all(order.map((i) => tokens[i].getAddress())),
        sellingAmounts: order.map(() => 1n),
        sellingEstimatedUnderlyingAmounts: order.map(() => 1_000_000n),
      },
    });
  }

  /** Token indices in the order their sells were executed this epoch. */
  async function executedSells(): Promise<number[]> {
    const events = await f.lo.queryFilter(f.lo.filters.EpochSellExecuted());
    const addresses = await Promise.all(tokens.map((t) => t.getAddress()));
    return events.map((e) => addresses.indexOf(e.args.asset as string));
  }

  async function failBAfterAExecuted() {
    await f.startEpochAndSeal();
    await adapters[B].setSellReverts(true);
    await f.perform(await legPayload([A, B, C])); // A executes (cursor = 1), B fails
    expect(await f.lo.completedInCurrentMinibatch()).to.equal(1n);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([await tokens[B].getAddress()]);
  }

  it("stable prefix after a failure: every entry executes exactly once and the leg completes", async function () {
    await failBAfterAExecuted();
    await f.perform(await legPayload([A, C])); // honest re-proof: B dropped, prefix kept

    expect(await executedSells()).to.deep.equal([A, C]);
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
  });

  it("documents the assumption: the LO does not itself detect a reordered prefix (A repeats, C is skipped)", async function () {
    await failBAfterAExecuted();
    await f.perform(await legPayload([C, A])); // a proof that reorders the executed prefix

    // Not a desired outcome: it shows why the guest must keep the prefix stable (external:sp1-guest-leg-order-stable).
    expect(await executedSells()).to.deep.equal([A, A]);
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
  });
});
