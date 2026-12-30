import * as dotenv from "dotenv";
import { defineConfig } from "hardhat/config";
import hardhatToolboxMochaEthers from "@nomicfoundation/hardhat-toolbox-mocha-ethers";
import hardhatTypechain from "@nomicfoundation/hardhat-typechain";

dotenv.config({ quiet: true });

const config = defineConfig({
  plugins: [hardhatToolboxMochaEthers, hardhatTypechain],
  coverage: {
    skipFiles: ["contracts/test/**"],
  },
  defaultNetwork: "hardhat",
  solidity: {
    npmFilesToBuild: [
      "@openzeppelin/contracts/token/ERC20/IERC20.sol",
      "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol",
      "@openzeppelin/contracts/interfaces/IERC4626.sol",
      "@openzeppelin/contracts/governance/TimelockController.sol",
      // Upstream SP1 verifier, used by tests. The version directory must match the prover's SP1 circuit version.
      "sp1-contracts/contracts/src/v6.1.0/SP1VerifierGroth16.sol",
    ],
    compilers: [
      {
        version: "0.8.34",
        settings: {
          optimizer: {
            enabled: true,
            runs: 10,
          },
          viaIR: true,
          evmVersion: "cancun",
        },
      },
    ],
  },

  networks: {
    // `hardhat test` connects to the built-in `default` network, not `hardhat`: the size limit is lifted here so that
    // the LiquidityOrchestrator test harnesses (subclasses of the production contract) can be deployed.
    default: {
      type: "edr-simulated",
      allowUnlimitedContractSize: true,
    },
    hardhat: {
      type: "edr-simulated",
      chainType: "l1",
      chainId: 31337,
      initialBaseFeePerGas: 0,
      allowUnlimitedContractSize: true,
    },
    localhost: {
      type: "http",
      chainType: "l1",
      url: "http://127.0.0.1:8545",
    },
    ...((process.env.SEPOLIA_RPC_URL ?? process.env.RPC_URL)
      ? {
          sepolia: {
            type: "http",
            chainType: "l1",
            url: process.env.SEPOLIA_RPC_URL ?? process.env.RPC_URL!,
            accounts: [process.env.DEPLOYER_PRIVATE_KEY, process.env.LP_PRIVATE_KEY].filter((k): k is string => !!k),
            chainId: 11155111,
          },
        }
      : {}),
  },
});

export default config;
