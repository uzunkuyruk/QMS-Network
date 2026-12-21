/**
 * Puts every part of a fresh QMS Testnet deployment to real use, so the app and QMS Scan show a
 * live system: ETH and BTC vaults, a qUSD/tWETH market, savings, the stability pool, a PSM swap
 * and a redemption against another vault.
 *
 *   USER_KEY=0x... OTHER_KEY=0x... npx tsx scripts/seed-testnet.ts
 *
 * Both keys need a little QMS for gas. The signed prices must be live (run the oracle first).
 */
import { formatEther, maxUint256, parseEther, parseUnits, type Address, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import {
  ConstantProductPoolAbi,
  HybridOracleAbi,
  QUSDAbi,
  SavingsQUSDAbi,
  StabilityPoolAbi,
  TestTokenAbi,
  VaultEngineAbi,
} from '../src/abi.js';
import { clients, withHeadroom } from '../src/chain.js';
import { envHex, ETH_USD, loadDeployment } from '../src/config.js';

const dep = loadDeployment();
const need = (a: Address | undefined, name: string): Address => {
  if (!a) throw new Error(`${name} missing from the deployment file`);
  return a;
};
const qusd = need(dep.QUSD, 'QUSD');
const wbtc = need(dep.TestWBTC, 'TestWBTC');
const usdc = need(dep.TestUSDC, 'TestUSDC');
const savings = need(dep.SavingsQUSD, 'SavingsQUSD');
const pool = need(dep.StabilityPool, 'StabilityPool');
const market = need(dep.Market, 'Market');

function actor(key: Hex) {
  const account = privateKeyToAccount(key);
  const { pub, wallet } = clients(account);
  const send = async (label: string, address: Address, abi: any, functionName: string, args: readonly unknown[] = []) => {
    const { request } = await pub.simulateContract({ account, address, abi, functionName, args } as any);
    const gas = withHeadroom(await pub.estimateContractGas({ account, address, abi, functionName, args } as any));
    const hash = await wallet!.writeContract({ ...(request as any), gas });
    const rc = await pub.waitForTransactionReceipt({ hash });
    console.log(`${account.address.slice(0, 8)} ${label}: ${rc.status} ${hash}`);
    if (rc.status !== 'success') throw new Error(`${label} failed`);
  };
  const faucet = async (token: Address, label: string) => {
    try {
      await send(`faucet ${label}`, token, TestTokenAbi, 'faucet');
    } catch (e) {
      console.log(`${account.address.slice(0, 8)} faucet ${label}: skipped (${String(e).match(/TooSoon|[A-Za-z]+Error/)?.[0] ?? 'error'})`);
    }
  };
  const approve = (token: Address, spender: Address, label: string) =>
    send(`approve ${label}`, token, TestTokenAbi, 'approve', [spender, maxUint256]);
  return { account, pub, send, faucet, approve };
}

const user = actor(envHex('USER_KEY'));
const other = actor(envHex('OTHER_KEY'));
const { pub } = user;
const [ethPrice] = await pub.readContract({ address: dep.HybridOracle, abi: HybridOracleAbi, functionName: 'getPrice', args: [ETH_USD] });
console.log(`ETH/USD ${formatEther(ethPrice)}`);

// 1. Another user opens an ETH vault that will later be redeemed against.
await other.faucet(dep.TestWETH, 'tWETH');
await other.approve(dep.TestWETH, dep.VaultEngine, 'tWETH');
await other.send('deposit 6 tWETH', dep.VaultEngine, VaultEngineAbi, 'deposit', [dep.TestWETH, parseEther('6'), other.account.address]);
await other.send('borrow 3,000 qUSD', dep.VaultEngine, VaultEngineAbi, 'borrow', [dep.TestWETH, parseEther('3000'), other.account.address]);

// 2. The main user: an ETH vault and a BTC vault.
await user.faucet(dep.TestWETH, 'tWETH');
await user.faucet(wbtc, 'tWBTC');
await user.faucet(usdc, 'tUSDC');
await user.approve(dep.TestWETH, dep.VaultEngine, 'tWETH to engine');
await user.approve(wbtc, dep.VaultEngine, 'tWBTC to engine');
await user.send('deposit 7 tWETH', dep.VaultEngine, VaultEngineAbi, 'deposit', [dep.TestWETH, parseEther('7'), user.account.address]);
await user.send('borrow 5,000 qUSD', dep.VaultEngine, VaultEngineAbi, 'borrow', [dep.TestWETH, parseEther('5000'), user.account.address]);
await user.send('deposit 0.25 tWBTC', dep.VaultEngine, VaultEngineAbi, 'deposit', [wbtc, parseUnits('0.25', 8), user.account.address]);
await user.send('borrow 5,000 qUSD', dep.VaultEngine, VaultEngineAbi, 'borrow', [wbtc, parseEther('5000'), user.account.address]);

// 3. A qUSD/tWETH market at the oracle price: 2 tWETH against their dollar value in qUSD.
const twoEth = parseEther('2');
const qusdSide = (twoEth * ethPrice) / 10n ** 18n;
await user.approve(qusd, market, 'qUSD to market');
await user.approve(dep.TestWETH, market, 'tWETH to market');
await user.send(`market: add 2 tWETH + ${formatEther(qusdSide)} qUSD`, market, ConstantProductPoolAbi, 'addLiquidity', [qusdSide, twoEth, 0n, user.account.address]);

// 4. Savings, the stability pool and the PSM.
await user.approve(qusd, savings, 'qUSD to savings');
await user.send('save 1,500 qUSD', savings, SavingsQUSDAbi, 'deposit', [parseEther('1500'), user.account.address]);
await user.approve(qusd, pool, 'qUSD to stability pool');
await user.send('stability pool: 1,500 qUSD', pool, StabilityPoolAbi, 'deposit', [parseEther('1500')]);
await user.approve(usdc, dep.VaultEngine, 'tUSDC to PSM');
await user.send('PSM: sell 1,000 tUSDC', dep.VaultEngine, VaultEngineAbi, 'psmSell', [parseUnits('1000', 6), user.account.address]);

// 5. Redemption: 500 qUSD for $500 of the other user's ETH, minus the fee left in their vault.
await user.send('redeem 500 qUSD against another vault', dep.VaultEngine, VaultEngineAbi, 'redeem', [
  dep.TestWETH,
  other.account.address,
  parseEther('500'),
  0n,
  user.account.address,
]);

const bal = await pub.readContract({ address: qusd, abi: QUSDAbi, functionName: 'balanceOf', args: [user.account.address] });
console.log(`done; user holds ${formatEther(bal)} qUSD`);
