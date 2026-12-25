<div align="center">

<img src="https://bundledblocks.com/miner-cat.svg" alt="Bundled Blocks pixel-art mining cat" width="144">

# BUNDLED BLOCKS

### GRAB A PICK. MINE $BLOCKS.

**An independent, Bitcoin-inspired mining experiment built on Robinhood Chain in support of Bundle Cat AI.**

[**⛏ ENTER THE MINE**](https://bundledblocks.com/) · [**TECHNICAL WHITEPAPER**](https://bundledblocks.com/docs/) · [**BUNDLE CAT AI**](https://x.com/BundleCatAI)

`$BUN` → `MINERS` → `$BLOCKS`

</div>

---

## Built for the $BUN ecosystem

What happens when you take the scarcity mechanics of Bitcoin, combine them with the energy of the Bundle Cat AI community, and build a completely new mining experience on Robinhood Chain?

**Bundled Blocks.**

The idea is simple: give $BUN another purpose.

Bundled Blocks transforms BUN into time-limited mining positions that participate in the issuance of $BLOCKS. Every hour, a new protocol round closes. Eligible miners compete for a predefined block reward through cryptographically verifiable random selection.

No mining hardware. No competitive hash computation. No constant transaction signing to keep your miners active.

Just BUN, blocks and a cat with a pickaxe.

**Built by a community member, for the community.** Bundled Blocks is an independent experiment supporting [Bundle Cat AI](https://x.com/BundleCatAI), not an official Bundle Cat AI product or a claim on its assets.

## ⛏ How it works

1. **Activate a miner.** Each miner costs 100 BUN.
2. **Enter the mining network.** Your miner is eligible for 168 hourly rounds (7 days).
3. **Compete for blocks.** Each eligible miner has equal selection weight. Holding more active miners increases your share of the total mining network.
4. **Verify the winner.** The protocol uses delayed, cryptographically verifiable drand randomness rather than a developer-selected winner.
5. **Claim your BLOCKS.** Winning rewards vest linearly over 30 days from the scheduled round end. Claim transactions transfer the unlocked amount.

There is no guaranteed reward. A miner may expire without winning a block.

## Protocol at a glance

| Parameter | Specification |
| :--- | :--- |
| Network | Robinhood Chain |
| Mining currency | BUN |
| Reward token | BLOCKS |
| Miner activation cost | 100 BUN |
| Miner lifespan | 7 days / 168 rounds |
| Round interval | 1 hour |
| Initial block subsidy | ~4,771.689 BLOCKS |
| Halving interval | 2,190 hourly rounds (~91.25 days) |
| Genesis allocation | 100,000 BLOCKS (seed liquidity and matching reserve) |
| Maximum token cap | 20,999,999 BLOCKS |
| Winner reveal delay | At least 97 hours after round end |
| Reward vesting | 30 days |
| Liquidity mechanism | Uniswap v4 |
| Randomness | drand BN254 BLS signature verification |

## Scarcity, by design

Bundled Blocks borrows the principle of diminishing block subsidies from Bitcoin, not its consensus mechanism.

Each halving era contains 2,190 rounds. The scheduled subsidy is calculated using integer arithmetic:

```text
era(r)       = floor(r / 2190)
reward(r)    = floor((mining_budget >> (era(r) + 1)) / 2190)
mining_budget = (20,999,999 − 100,000) × 10^18
```

Here, rewards are expressed in the token's smallest units, and `>>` denotes a binary right shift.

| Era | Approximate BLOCKS per eligible round |
| :--- | ---: |
| Genesis era | 4,771.689 |
| First halving | 2,385.845 |
| Second halving | 1,192.922 |
| Third halving | 596.461 |
| Fourth halving | 298.231 |

Issuance declines over time and ultimately rounds to zero. Under the defined schedule, even with every eligible reward claimed, total supply remains strictly below 21 million BLOCKS. Empty rounds do not create rewards, and unclaimed rewards are not included in minted supply.

Explore the [interactive emission charts and full mathematical specification](https://bundledblocks.com/docs/).

## BUN at the heart of the protocol

Each miner activation allocates its 100 BUN cost as follows:

| Allocation | BUN | Share |
| :--- | ---: | ---: |
| BLOCKS/BUN liquidity mechanism | 95 | 95% |
| Project maintenance (developer wallet) | 5 | 5% |

The liquidity mechanism adds liquidity to the protocol's designated Uniswap v4 position, with swap-and-add functionality where required. This makes BUN an integral part of the protocol's operation rather than simply a token displayed on the dashboard.

The maintenance allocation supports continued development; its use is not enforced by the contracts. The LP position is developer-owned, not permanently locked, and its owner can collect fees or remove liquidity. The 95% figure is the gross allocation to the liquidity mechanism, not a guaranteed net liquidity increase.

## Verifiable mining, not proof of work

For a round with `N` eligible miners, a wallet holding `m` eligible miners has an intended selection probability of:

```text
P(win) = m / N
```

The eligibility snapshot is determined by the round's scheduled cutoff. A predetermined future drand beacon round supplies public randomness, authenticated on-chain using a BLS proof. The 97-hour delay is designed to provide a buffer against timestamp-related manipulation.

The result can be derived without a settlement transaction every hour. Claim-on-demand settlement avoids requiring an operator to submit and pay for each round, although purchases and reward claims still require network gas.

These are application-layer protocol rounds, **not Robinhood Chain consensus blocks**.

## Explore the contracts

| Component | Role |
| :--- | :--- |
| `BlocksToken` | Capped ERC-20 issuance and deterministic halving schedule |
| `BlocksMiningLazy` | Miner registration, eligibility, winner selection and lazy settlement |
| `BlocksDrandVerifier` | Verification of drand randomness signatures |
| `BlocksVestingLazy` | Linear reward vesting and claims |
| `BlocksV4Liquidity` | Uniswap v4 liquidity allocation and swap-and-add logic |
| `BlocksV4Launch` | Deployment and initial protocol configuration |

### Mainnet references

| Contract | Address |
| :--- | :--- |
| BLOCKS token | `0x130083a77Eb384418D8EDFA4e62B210B2C0CbDa2` |
| BUN token | `0x07ebb29a38fbcb41563817e5e19f2cec619c90d2` |
| Mining controller | `0x166D2DB095e31676CA01e12D0aEbde7649Ed45B9` |
| Vesting | `0x41FDA26E49f7ff41eD6a21A3a6Dbe49f2dA4FCE4` |
| Liquidity adapter | `0x559857E5c0C7C40cDD22387F2Bef7dc7460EaF96` |
| drand verifier | `0x1B56893687007a16144D6b6De1004Bb2b7b67D1b` |
| Launch contract | `0x933eFe61F0c919558A62Bc395081adD521920c2F` |

## Development

Built with Solidity and Foundry, with OpenZeppelin, Uniswap v4 and BLS verification dependencies.

```bash
git clone --recurse-submodules https://github.com/xqft1/bundled-blocks.git
cd bundled-blocks
forge build --optimize --optimizer-runs 200
```

The repository includes unit, fuzz and fork-test coverage developed against Robinhood Chain. Mainnet fork tests require access to an RPC endpoint; some drand integration tests also require a real beacon proof.

## Experimental by nature

Bundled Blocks is an experimental, unaudited protocol. Cryptographic verification and automated tests are not guarantees against vulnerabilities. The protocol depends on chain infrastructure, the randomness beacon and external liquidity infrastructure; new miner purchases can be paused by the designated guardian.

The developer-owned LP position, external dependencies, volatility and liquidity conditions all introduce risk. Participants may receive no reward, and tokens may lose their entire value. Review the contracts, technical whitepaper and any wallet security warnings before interacting.

---

<div align="center">

### ONE HOUR. ONE BLOCK. ONE CAT WITH A PICKAXE.

**Built on Robinhood Chain. Powered by BUN. Inspired by Bitcoin.**

[**BUNDLED BLOCKS**](https://bundledblocks.com/) · [**BUNDLE CAT AI**](https://x.com/BundleCatAI)

An independent community experiment developed by [xqft](https://x.com/xqft7).

</div>
