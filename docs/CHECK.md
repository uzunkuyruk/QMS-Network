# Check it yourself

Three checks against the live QMS Testnet deployment. They need Node.js 22 or later, and no wallet
or key.

```bash
git clone https://github.com/uzunkuyruk/QMS-Network
cd QMS-Network/services
npm install
```

## 1. Try to cheat the oracle

```bash
npm run tamper
```

This takes the newest price update from the chain and simulates it again, unchanged and then with
one thing altered each time. Only the unchanged one passes:

```
unchanged                       accepted
price raised by 1%              rejected: HybridEcdsaInvalid
ECDSA signature altered         rejected: HybridEcdsaInvalid
ECDSA valid, ML-DSA-44 altered  rejected: HybridMldsaInvalid
another ML-DSA-44 key           rejected: HybridKeyMismatch
sent a second time              rejected: StaleRound
```

The fourth line is the reason for the project. An attacker who can forge ECDSA, for example with a
quantum computer, still cannot set a price.

## 2. Check that the system is running

```bash
npm run health
```

It prints the age of the prices, the gas left for the oracle, whether every qUSD is accounted for,
the market price of qUSD and the state of the site. The same check runs every six hours in
[GitHub Actions](https://github.com/uzunkuyruk/QMS-Network/actions/workflows/health.yml).

## 3. Read a governance decision

```bash
npm run council -- show 0
```

This prints the first proposal of the risk agent, downloads its report and compares the report's
hash with the one on-chain. The transactions of the same proposal are in the
[README](../README.md#contracts).

## Use the site

Open the [site](https://qms-network-eight.vercel.app/) with a browser wallet such as Rabby or
MetaMask.

1. Follow the four steps at the top: connect, add the network, get QMS for gas, claim 10 tWETH.
2. Vault, Deposit: 3 tWETH.
3. Vault, Borrow: 1,000 qUSD. You need at least 100, and at least 160% collateral.
4. Peg: put some qUSD into savings, or swap it.

The tests run with `forge test` in `contracts/`; see the [README](../README.md#run-it-locally).
