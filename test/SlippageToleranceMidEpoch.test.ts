/**
 * setSlippageTolerance is intentionally not Idle-gated and not part of the epoch state commitment (#309, decision:
 * keep as is). These tests pin the semantics: owner only, changeable in any phase, the tolerance is read live per
 * executed entry, executed or failed entries are unaffected, and the committed epoch state does not change.
 */
import { expect } from "chai";
import { ethers } from "./helpers/hh";
import type { ControllableExecutionAdapter, MockUnderlyingAsset } from "../typechain-types";
import { deployEpochFixture, PHASE } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { emptyVaultState } from "./helpers/loPerformPayload";
import { resetNetwork } from "./helpers/resetNetwork";

describe("Slippage tolerance mid-epoch semantics (#309)", function () {
  let f: EpochFixture;
  const tokens: MockUnderlyingAsset[] = [];
  const adapters: ControllableExecutionAdapter[] = [];

  const ESTIMATE = 1_000_000n;
  const SHORTFALL_RETURN = 995_000n; // 0.5% below the estimate

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
    tokens.length = 0;
    adapters.length = 0;
    for (let i = 0; i < 2; i++) {
      const token = (await (
        await ethers.getContractFactory("MockUnderlyingAsset")
      ).deploy(18)) as unknown as MockUnderlyingAsset;
      const adapter = (await (
        await ethers.getContractFactory("ControllableExecutionAdapter")
      ).deploy(await f.underlying.getAddress())) as unknown as ControllableExecutionAdapter;
      await adapter.setSellReturn(SHORTFALL_RETURN);
      await f.config.addWhitelistedAsset(
        await token.getAddress(),
        await f.priceAdapter.getAddress(),
        await adapter.getAddress(),
      );
      tokens.push(token);
      adapters.push(adapter);
    }
    await f.createVault();
    await f.lo.setSlippageTolerance(100); // 1%
  });

  async function sellPayload(indices: number[]) {
    return f.committedPayload({
      vaults: [emptyVaultState()],
      sellLeg: {
        sellingTokens: await Promise.all(indices.map((i) => tokens[i].getAddress())),
        sellingAmounts: indices.map(() => 1n),
        sellingEstimatedUnderlyingAmounts: indices.map(() => ESTIMATE),
      },
    });
  }

  it("is owner only, including while an epoch is open", async function () {
    await f.startEpochAndSeal();
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
    await expect(f.lo.connect(f.automation).setSlippageTolerance(0)).to.be.revertedWithCustomError(
      f.lo,
      "NotAuthorized",
    );
    await expect(f.lo.connect(f.user).setSlippageTolerance(0)).to.be.revertedWithCustomError(f.lo, "NotAuthorized");
    await expect(f.lo.connect(f.owner).setSlippageTolerance(10_001)).to.be.revertedWithCustomError(
      f.lo,
      "InvalidArguments",
    );
  });

  it("can be changed in SellingLeg without touching the committed epoch state", async function () {
    await f.startEpochAndSeal();
    const before = (await f.lo.getEpochState()).epochStateCommitment;
    await f.lo.setSlippageTolerance(0);
    await f.lo.setSlippageTolerance(500);
    expect((await f.lo.getEpochState()).epochStateCommitment).to.equal(before);
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
  });

  it("baseline: a 0.5% shortfall is accepted at 1% tolerance", async function () {
    await f.startEpochAndSeal();
    await f.perform(await sellPayload([0]));
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([]);
  });

  it("the tolerance is read live: lowering it before an entry executes makes that entry fail", async function () {
    await f.startEpochAndSeal();
    const payload = await sellPayload([0]);
    await f.lo.setSlippageTolerance(0);
    await f.perform(payload);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([await tokens[0].getAddress()]);
    expect(await f.lo.currentPhase()).to.equal(PHASE.SellingLeg);
  });

  it("an entry that already failed stays failed when the tolerance is raised afterwards", async function () {
    await f.startEpochAndSeal();
    await f.lo.setSlippageTolerance(0);
    await f.perform(await sellPayload([0]));
    expect(await f.lo.getFailedEpochTokens()).to.have.length(1);

    await f.lo.setSlippageTolerance(500);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([await tokens[0].getAddress()]);
  });

  it("an entry that already executed is unaffected by a later change", async function () {
    await f.lo.updateExecutionMinibatchSize(2);
    await f.startEpochAndSeal();
    // Token 1's adapter reverts so the minibatch stops after token 0 executed (completed = 1).
    await adapters[1].setSellReverts(true);
    await f.perform(await sellPayload([0, 1]));
    expect(await f.lo.completedInCurrentMinibatch()).to.equal(1n);

    await f.lo.setSlippageTolerance(0); // would reject token 0, but it is already done
    expect(await f.lo.completedInCurrentMinibatch()).to.equal(1n);
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([await tokens[1].getAddress()]);

    // Resume with the re-derived commitment; the guest drops the failed token, the executed prefix is skipped.
    await f.perform(await sellPayload([0]));
    expect(await f.lo.getFailedEpochTokens()).to.deep.equal([await tokens[1].getAddress()]);
    expect(await f.lo.currentPhase()).to.equal(PHASE.BuyingLeg);
  });
});
