# Build with qUSD

How to use qUSD, the price oracle and the ML-DSA-44 verifier from your own contracts on QMS
Testnet. Everything here is free to call and needs no permission from us. It is a testnet and not
audited, and a future version may get new addresses. The current ones are always in
[`services/deployments/19480.json`](../services/deployments/19480.json).

The examples below live in [`contracts/examples`](../contracts/examples) and are tested in
[`Examples.t.sol`](../contracts/test/Examples.t.sol).

| What | Address (chain ID 19480) |
|---|---|
| qUSD, 18 decimals, ERC-20 with ERC-2612 permit | `0x7A40428a3c8332275900C3Bcbc3FCD80981AC9ba` |
| HybridOracle | `0x6daa700c2857f61fdeaef6f46da21641214005cd` |
| MLDSA44VerifierFast | `0x91a5da23cf822d220a9e87c9d079e3854d3e901a` |
| SavingsQUSD (sqUSD), ERC-4626, 24 decimals | `0xb36e8239b9851f8c46964d11c03020647f7e53c8` |
| VaultEngine | `0xb8d544cf5a6b8a17f105050b6c49498bbe86490d` |

## Get qUSD for testing

On the [site](https://qms-network-eight.vercel.app/): claim tWETH, deposit it, borrow qUSD. Or claim
tUSDC in the Peg section and swap it 1:1.

## Accept qUSD

qUSD is a plain ERC-20: no transfer fee, no blocklist, no pause on transfers. With ERC-2612 permit
the buyer signs a message instead of sending an approve transaction first.
[`PayWithQusd.sol`](../contracts/examples/PayWithQusd.sol) takes a payment for an order in one
transaction.

## Read a signed price

```solidity
interface IPriceOracle {
    function getPrice(bytes32 feedId) external view returns (uint256 price, uint256 updatedAt);
}

(uint256 price,) = IPriceOracle(0x6DAA700C2857F61FdEAEF6F46Da21641214005cD).getPrice(keccak256("ETH/USD"));
```

- The price is in USD with 18 decimals. The feeds are `ETH/USD` and `BTC/USD`.
- `getPrice` reverts when the price is more than an hour old or frozen after a jump of more than
  10%. Decide what your contract does then; do not fall back to an old price.
- One signer publishes the prices today. Do not use them for anything of value.

[`PriceConsumer.sol`](../contracts/examples/PriceConsumer.sol) shows both the reverting read and a
read that returns a flag.

## Check a post-quantum signature

The verifier implements ML-DSA-44 from FIPS 204 and holds no state, so any contract can share it.

1. Once, turn the signer's 1,312-byte public key into its expanded form with `expandKey(pk)` and
   store `keccak256` of the result. This costs about 6 million gas.
2. For each signature, pass the expanded key again, compare its hash with the stored one, and call
   `verifyExpanded(ek, message, ctx, sig)`. This costs about 1.31 million gas, plus calldata.

[`HybridAuth.sol`](../contracts/src/crypto/HybridAuth.sol) does step 2 together with ECDSA, so a
signature counts only when both are valid.
[`HybridVault.sol`](../contracts/examples/HybridVault.sol) uses it to hold tokens that leave only
with both signatures.

To sign from TypeScript, see [`services/src/hybrid.ts`](../services/src/hybrid.ts). Three things to
get right:

- Put the chain ID, your contract's address and a nonce into the signed message. EIP-712 does the
  first two.
- Use your own `ctx` string, so a signature made for another contract does not fit yours.
- QMS Testnet limits a transaction to 16.78 million gas. Leave room for the calldata.

## Questions

[Open an issue](https://github.com/uzunkuyruk/QMS-Network/issues/new/choose).
