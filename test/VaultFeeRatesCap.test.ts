/**
 * Vault fee rates are capped at 10_000 bps (100%) each, at creation and in updateFeeModel (#307). The fee-change
 * cooldown still delays any new rate.
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { OrionTransparentVault } from "../typechain-types";
import { deployEpochFixture } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { resetNetwork } from "./helpers/resetNetwork";

const UINT16_MAX = 65_535n;
const MAX_RATE = 10_000n;
const HIGH_WATER_MARK = 3;

describe("Vault fee rates are capped at 100% (#307)", function () {
  let f: EpochFixture;

  before(async function () {
    await resetNetwork();
  });

  beforeEach(async function () {
    this.timeout(120_000);
    f = await deployEpochFixture();
  });

  async function createVault(perf: bigint, mgmt: bigint): Promise<OrionTransparentVault> {
    const tx = await f.factory
      .connect(f.manager)
      .createVault(
        f.strategist.address,
        "Fee Vault",
        "FEE",
        HIGH_WATER_MARK,
        perf,
        mgmt,
        ethers.ZeroAddress,
        ethers.ZeroAddress,
        ethers.ZeroAddress,
      );
    const receipt = await tx.wait();
    const log = receipt!.logs.find((l) => {
      try {
        return f.factory.interface.parseLog(l)?.name === "OrionVaultCreated";
      } catch {
        return false;
      }
    });
    return (await ethers.getContractAt(
      "OrionTransparentVault",
      f.factory.interface.parseLog(log!)!.args[0] as string,
    )) as unknown as OrionTransparentVault;
  }

  it("accepts rates of exactly 100% at creation", async function () {
    const vault = await createVault(MAX_RATE, MAX_RATE);
    const model = await vault.activeFeeModel();
    expect(model.performanceFee).to.equal(MAX_RATE);
    expect(model.managementFee).to.equal(MAX_RATE);
  });

  it("rejects either rate above 100% at creation", async function () {
    for (const [perf, mgmt] of [
      [MAX_RATE + 1n, 0n],
      [0n, MAX_RATE + 1n],
      [UINT16_MAX, UINT16_MAX],
    ]) {
      await expect(createVault(perf, mgmt)).to.be.revertedWithCustomError(f.factory, "InvalidArguments");
    }
  });

  it("rejects either rate above 100% in updateFeeModel, and delays a valid one by the cooldown", async function () {
    const vault = await createVault(1_000n, 100n);
    for (const [perf, mgmt] of [
      [MAX_RATE + 1n, 0n],
      [0n, MAX_RATE + 1n],
    ]) {
      await expect(vault.connect(f.manager).updateFeeModel(HIGH_WATER_MARK, perf, mgmt)).to.be.revertedWithCustomError(
        vault,
        "InvalidArguments",
      );
    }

    await vault.connect(f.manager).updateFeeModel(HIGH_WATER_MARK, MAX_RATE, MAX_RATE);
    expect((await vault.activeFeeModel()).performanceFee).to.equal(1_000n);

    await networkHelpers.time.increase(Number(await f.config.feeChangeCooldownDuration()) + 1);
    expect((await vault.activeFeeModel()).performanceFee).to.equal(MAX_RATE);
  });

  it("only the manager can change the rates", async function () {
    const vault = await createVault(1_000n, 100n);
    await expect(vault.connect(f.owner).updateFeeModel(HIGH_WATER_MARK, 0, 0)).to.be.revertedWithCustomError(
      vault,
      "NotAuthorized",
    );
  });
});
