// Pure liquidation sizing and transaction building. No I/O here, so every rule is unit-tested.
import { encodeFunctionData, maxUint256, zeroAddress, type Address, type Hex } from "viem";
import { evaultAbi, evcAbi } from "./abi.ts";

export const BPS = 10_000n;

export interface Opportunity {
  market: Address;
  violator: Address;
  collateral: Address; // the escrow vault
  maxRepay: bigint; // borrow-asset units
  maxYield: bigint; // escrow shares
}

export interface Pricing {
  /** Value of `maxYield` escrow shares in the market's unit of account (mid price). */
  maxYieldValue: bigint;
  /** Value of `maxRepay` borrow-asset units in the unit of account (mid price). */
  maxRepayValue: bigint;
}

export interface Plan extends Opportunity {
  repay: bigint;
  minYield: bigint;
  expectedYield: bigint;
  repayValue: bigint;
  yieldValue: bigint;
  profitValue: bigint;
}

/** Why a liquidation is not taken. When it was sized, the profit and the repaid value come with it, for the log. */
export type Skip = { skip: string; profitValue?: bigint; repayValue?: bigint };

/**
 * Size a liquidation. EVK lets a liquidator repay any part of `maxRepay` and receive the matching part of
 * `maxYield`. The bot repays as much as its balance of the borrow asset allows and requires the collateral it gets to
 * be worth at least `minProfitBps` more than the debt it takes on.
 */
export function plan(
  o: Opportunity,
  p: Pricing,
  balance: bigint,
  minProfitBps: bigint,
  yieldToleranceBps: bigint,
): Plan | Skip {
  if (o.maxRepay === 0n || o.maxYield === 0n) return { skip: "not liquidatable" };
  if (balance === 0n) return { skip: "no borrow-asset balance" };
  const repay = balance < o.maxRepay ? balance : o.maxRepay;
  const expectedYield = (o.maxYield * repay) / o.maxRepay;
  if (expectedYield === 0n) return { skip: "yield rounds to zero" };
  const yieldValue = (p.maxYieldValue * repay) / o.maxRepay;
  const repayValue = (p.maxRepayValue * repay) / o.maxRepay;
  const profitValue = yieldValue - repayValue;
  if (profitValue <= 0n) return { skip: `no profit (${profitValue}) at the mid`, profitValue, repayValue };
  if (profitValue * BPS < repayValue * minProfitBps) {
    return { skip: `profit ${profitValue} below ${minProfitBps} bps of ${repayValue}`, profitValue, repayValue };
  }
  const minYield = (expectedYield * (BPS - yieldToleranceBps)) / BPS;
  return { ...o, repay, minYield, expectedYield, repayValue, yieldValue, profitValue };
}

export interface BatchItem {
  targetContract: Address;
  onBehalfOfAccount: Address;
  value: bigint;
  data: Hex;
}

/**
 * One EVC batch, one transaction: take the violator's debt and collateral, repay the debt from the liquidator's own
 * balance, release the controller, and optionally redeem the seized escrow shares to the underlying token. The
 * liquidator's account is checked once, at the end, when it holds no debt, so it does not need the seized escrow
 * vault enabled as collateral. It must not enable it: the EVC keeps at most 10 collaterals per account and the bot
 * never needs one, so enabling a new escrow on every liquidation would stop the bot at its eleventh asset (OM-R2 L-3).
 */
export function buildBatch(evc: Address, liquidator: Address, pl: Plan, redeemCollateral: boolean): BatchItem[] {
  const self = (data: Hex): BatchItem => ({ targetContract: evc, onBehalfOfAccount: zeroAddress, value: 0n, data });
  const on = (target: Address, data: Hex): BatchItem => ({
    targetContract: target,
    onBehalfOfAccount: liquidator,
    value: 0n,
    data,
  });
  const items: BatchItem[] = [
    self(encodeFunctionData({ abi: evcAbi, functionName: "enableController", args: [liquidator, pl.market] })),
    on(
      pl.market,
      encodeFunctionData({
        abi: evaultAbi,
        functionName: "liquidate",
        args: [pl.violator, pl.collateral, pl.repay, pl.minYield],
      }),
    ),
    on(pl.market, encodeFunctionData({ abi: evaultAbi, functionName: "repay", args: [maxUint256, liquidator] })),
    on(pl.market, encodeFunctionData({ abi: evaultAbi, functionName: "disableController" })),
  ];
  if (redeemCollateral) {
    items.push(
      on(
        pl.collateral,
        encodeFunctionData({ abi: evaultAbi, functionName: "redeem", args: [maxUint256, liquidator, liquidator] }),
      ),
    );
  }
  return items;
}

/**
 * The market's collaterals that the violator has enabled on the EVC. EVK's checkLiquidation reverts
 * (E_CollateralDisabled) for any other one, which says nothing about the oracle, so the bot asks only for these.
 */
export function collateralsToCheck(marketCollaterals: readonly Address[], enabled: readonly Address[]): Address[] {
  const on = new Set(enabled.map((a) => a.toLowerCase()));
  return marketCollaterals.filter((c) => on.has(c.toLowerCase()));
}

/**
 * The default floor: take a liquidation only when its profit at the mid is above the gas it is expected to cost, both
 * in the market's unit of account. `gasCostValue` prices the expected use (LIQUIDATION_GAS x the gas price), not the
 * MAX_GAS limit: unused gas is not charged.
 */
export function coverGas(p: Plan, gasCostValue: bigint): Skip | (Plan & { gasCostValue: bigint }) {
  if (p.profitValue <= gasCostValue) {
    return { skip: `profit ${p.profitValue} does not cover gas ${gasCostValue}`, profitValue: p.profitValue, repayValue: p.repayValue };
  }
  return { ...p, gasCostValue };
}
