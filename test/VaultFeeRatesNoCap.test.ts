/**
 * Vault fee rates have no on-chain maximum (#307, decision: no cap; the NatSpec used to claim "capped by protocol
 * limits"). These tests pin the actual behaviour: any uint16 basis-point rate is accepted at creation and in
 * updateFeeModel, and the fee-change cooldown is the safeguard (new rates are not active until it elapses).
 */
import { expect } from "chai";
import { ethers, networkHelpers } from "./helpers/hh";
import type { OrionTransparentVault } from "../typechain-types";
import { deployEpochFixture } from "./helpers/epochFixture";
import type { EpochFixture } from "./helpers/epochFixture";
import { resetNetwork } from "./helpers/resetNetwork";

const UINT16_MAX = 65_535n;
const HIGH_WATER_MARK = 3;

describe("Vault fee rates: no on-chain cap, cooldown is the safeguard (#307)", function () {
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

  it("accepts the maximum uint16 rates at creation (above 100%)", async function () {
    const vault = await createVault(UINT16_MAX, UINT16_MAX);
    const model = await vault.activeFeeModel();
    expect(model.performanceFee).to.equal(UINT16_MAX);
    expect(model.managementFee).to.equal(UINT16_MAX);
  });

  it("accepts the maximum uint16 rates in updateFeeModel, but only activates them after the cooldown", async function () {
    const vault = await createVault(1_000n, 100n);
    await vault.connect(f.manager).updateFeeModel(HIGH_WATER_MARK, UINT16_MAX, UINT16_MAX);

    const during = await vault.activeFeeModel();
    expect(during.performanceFee).to.equal(1_000n);
    expect(during.managementFee).to.equal(100n);

    await networkHelpers.time.increase(Number(await f.config.feeChangeCooldownDuration()) + 1);
    const after = await vault.activeFeeModel();
    expect(after.performanceFee).to.equal(UINT16_MAX);
    expect(after.managementFee).to.equal(UINT16_MAX);
  });

  it("only the manager can change the rates", async function () {
    const vault = await createVault(1_000n, 100n);
    await expect(vault.connect(f.owner).updateFeeModel(HIGH_WATER_MARK, 0, 0)).to.be.revertedWithCustomError(
      vault,
      "NotAuthorized",
    );
  });
});
