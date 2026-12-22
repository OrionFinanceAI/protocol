import { ethers, networkHelpers } from "./hh";
import type { SignerWithAddress } from "@nomicfoundation/hardhat-ethers/signers";
import type {
  LiquidityOrchestrator,
  MockExecutionAdapter,
  MockPriceAdapter,
  MockSP1Verifier,
  MockUnderlyingAsset,
  OrionConfig,
  OrionTransparentVault,
  PriceAdapterRegistry,
  TransparentVaultFactory,
  UpgradeableBeacon,
} from "../../typechain-types";
import { deployUUPSProxy, deployOrionConfigForTests } from "./deployUpgradeable";
import { emptyVaultState, encodePerformPayload } from "./loPerformPayload";
import type { BuyLegPayload, SellLegPayload, VaultStatePayload } from "./loPerformPayload";

export const PHASE = { Idle: 0, StateCommitment: 1, SellingLeg: 2, BuyingLeg: 3, ProcessVaultOperations: 4 } as const;

export interface EpochFixture {
  owner: SignerWithAddress;
  automation: SignerWithAddress;
  manager: SignerWithAddress;
  strategist: SignerWithAddress;
  user: SignerWithAddress;
  config: OrionConfig;
  lo: LiquidityOrchestrator;
  factory: TransparentVaultFactory;
  underlying: MockUnderlyingAsset;
  priceAdapter: MockPriceAdapter;
  executionAdapter: MockExecutionAdapter;
  createVault(holderAccessControl?: string): Promise<OrionTransparentVault>;
  perform(payload?: {
    publicValues: string;
    proofBytes: string;
    statesBytes: string;
  }): ReturnType<LiquidityOrchestrator["performUpkeep"]>;
  committedPayload(args?: {
    vaults?: VaultStatePayload[];
    sellLeg?: SellLegPayload;
    buyLeg?: BuyLegPayload;
  }): Promise<{ publicValues: string; proofBytes: string; statesBytes: string }>;
  startEpochAndSeal(): Promise<void>;
}

/**
 * Real LiquidityOrchestrator behind a UUPS proxy with an always-accepting SP1 verifier, so tests can drive the whole
 * phase machine with hand-built payloads. The underlying (6 decimals) is the only whitelisted asset.
 */
export async function deployEpochFixture(): Promise<EpochFixture> {
  const [owner, automation, manager, strategist, user] = await ethers.getSigners();

  const underlying = (await (
    await ethers.getContractFactory("MockUnderlyingAsset")
  ).deploy(6)) as unknown as MockUnderlyingAsset;
  const config = await deployOrionConfigForTests(owner, await underlying.getAddress());
  const registry = await deployUUPSProxy<PriceAdapterRegistry>(
    "PriceAdapterRegistry",
    [await config.getAddress()],
    owner,
  );
  await config.setPriceAdapterRegistry(await registry.getAddress());

  const verifier = (await (await ethers.getContractFactory("MockSP1Verifier")).deploy()) as unknown as MockSP1Verifier;
  const vKey = "0x007ccff4696ddd1d62fec2a106aa50309ba0fdee8fc2bcbc9c0b5ea68fe200f3";
  const lo = await deployUUPSProxy<LiquidityOrchestrator>(
    "LiquidityOrchestrator",
    [await config.getAddress(), automation.address, await verifier.getAddress(), vKey],
    owner,
  );
  await config.setLiquidityOrchestrator(await lo.getAddress());

  const vaultImpl = await (await ethers.getContractFactory("OrionTransparentVault")).deploy();
  const beacon = (await (
    await ethers.getContractFactory("OrionUpgradeableBeacon")
  ).deploy(await vaultImpl.getAddress(), owner.address)) as unknown as UpgradeableBeacon;
  const factory = await deployUUPSProxy<TransparentVaultFactory>(
    "TransparentVaultFactory",
    [await config.getAddress(), await beacon.getAddress()],
    owner,
  );
  await config.setVaultFactory(await factory.getAddress());
  await config.addWhitelistedManager(manager.address);

  const priceAdapter = (await (
    await ethers.getContractFactory("MockPriceAdapter")
  ).deploy()) as unknown as MockPriceAdapter;
  const executionAdapter = (await (
    await ethers.getContractFactory("MockExecutionAdapter")
  ).deploy()) as unknown as MockExecutionAdapter;
  await config.addWhitelistedAsset(
    await underlying.getAddress(),
    await priceAdapter.getAddress(),
    await executionAdapter.getAddress(),
  );

  async function createVault(holderAccessControl: string = ethers.ZeroAddress): Promise<OrionTransparentVault> {
    const tx = await factory
      .connect(manager)
      .createVault(
        strategist.address,
        "Epoch Vault",
        "EPV",
        0,
        0,
        0,
        ethers.ZeroAddress,
        holderAccessControl,
        ethers.ZeroAddress,
      );
    const receipt = await tx.wait();
    const log = receipt!.logs.find((l) => {
      try {
        return factory.interface.parseLog(l)?.name === "OrionVaultCreated";
      } catch {
        return false;
      }
    });
    return (await ethers.getContractAt(
      "OrionTransparentVault",
      factory.interface.parseLog(log!)!.args[0] as string,
    )) as unknown as OrionTransparentVault;
  }

  const perform: EpochFixture["perform"] = (payload) => {
    const p = payload ?? { publicValues: "0x", proofBytes: "0x", statesBytes: "0x" };
    return lo.connect(automation).performUpkeep(p.publicValues, p.proofBytes, p.statesBytes);
  };

  const committedPayload: EpochFixture["committedPayload"] = async (args = {}) => {
    const { epochStateCommitment } = await lo.getEpochState();
    return encodePerformPayload({
      inputCommitment: epochStateCommitment,
      vaults: args.vaults ?? [emptyVaultState()],
      ...args,
    });
  };

  const startEpochAndSeal = async () => {
    await networkHelpers.time.increase(Number(await lo.epochDuration()) + 1);
    await perform(); // Idle -> StateCommitment
    await perform(); // seal (one vault per minibatch by default; callers with more vaults call perform again)
  };

  return {
    owner,
    automation,
    manager,
    strategist,
    user,
    config,
    lo,
    factory,
    underlying,
    priceAdapter,
    executionAdapter,
    createVault,
    perform,
    committedPayload,
    startEpochAndSeal,
  };
}
