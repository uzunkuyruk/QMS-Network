/** Conversions between the contracts' integer units and the risk model's floats. */
export const RAY = 10n ** 27n;
export const WAD = 10n ** 18n;
const YEAR = 365 * 24 * 3600;

/** Per-second ray growth factor -> APR (compounded). */
export function rayToApr(ray: bigint): number {
  const perSecMinusOne = Number(ray - RAY) / 1e27;
  return Math.expm1(Math.log1p(perSecMinusOne) * YEAR);
}

/** APR -> per-second ray growth factor. Accurate to ~1e-16 relative on the fee part. */
export function aprToRay(apr: number): bigint {
  const perSecMinusOne = Math.expm1(Math.log1p(apr) / YEAR);
  return RAY + BigInt(Math.round(perSecMinusOne * 1e18)) * 10n ** 9n;
}

export const wadToNum = (x: bigint): number => Number(x) / 1e18;
export const numToWad = (x: number): bigint => BigInt(Math.round(x * 1e6)) * 10n ** 12n;

/** On-chain Param enum order (VaultEngine.Param). */
export const PARAM_INDEX = {
  MinCollateralRatio: 0,
  LiquidationRatio: 1,
  LiquidationBonus: 2,
  DebtCeiling: 3,
  MinDebt: 4,
  StabilityFee: 5,
  RedemptionFee: 6,
  SavingsRate: 7,
  PsmCeiling: 8,
  PsmFee: 9,
} as const;
