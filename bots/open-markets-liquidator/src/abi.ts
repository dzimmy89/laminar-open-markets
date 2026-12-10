// Minimal ABIs for the contracts the bot reads and calls. Every function here is public and permissionless.
import { parseAbi } from "viem";

export const factoryAbi = parseAbi([
  "function marketCount() view returns (uint256)",
  "function marketAt(uint256 index) view returns (address)",
  "function assetOfEscrow(address escrow) view returns (address)",
]);

export const evaultAbi = parseAbi([
  "function asset() view returns (address)",
  "function oracle() view returns (address)",
  "function unitOfAccount() view returns (address)",
  "function LTVList() view returns (address[])",
  "function debtOf(address account) view returns (uint256)",
  "function balanceOf(address account) view returns (uint256)",
  "function convertToAssets(uint256 shares) view returns (uint256)",
  "function checkLiquidation(address liquidator, address violator, address collateral) view returns (uint256 maxRepay, uint256 maxYield)",
  "function liquidate(address violator, address collateral, uint256 repayAssets, uint256 minYieldBalance)",
  "function repay(uint256 amount, address receiver) returns (uint256)",
  "function disableController()",
  "function redeem(uint256 amount, address receiver, address owner) returns (uint256)",
  "event Borrow(address indexed account, uint256 assets)",
  "event Liquidate(address indexed liquidator, address indexed violator, address collateral, uint256 repayAssets, uint256 yieldBalance)",
]);

export const evcAbi = parseAbi([
  "struct BatchItem { address targetContract; address onBehalfOfAccount; uint256 value; bytes data; }",
  "function batch(BatchItem[] items) payable",
  "function enableController(address account, address vault) payable",
  "function enableCollateral(address account, address vault) payable",
  "function getControllers(address account) view returns (address[])",
  "function getCollaterals(address account) view returns (address[])",
]);

export const oracleAbi = parseAbi([
  "function getQuote(uint256 inAmount, address base, address quote) view returns (uint256)",
]);

export const erc20Abi = parseAbi([
  "function balanceOf(address account) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function decimals() view returns (uint8)",
  "function symbol() view returns (string)",
]);
