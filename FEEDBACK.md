# Uniswap developer feedback

Feedback for the Uniswap team from building Boomerang at ETHGlobal Agentic Markets.

## What we built with Uniswap

- **Swaps between protected tokens.** [`src/SwapAdapter.sol`](src/SwapAdapter.sol) calls the Uniswap v3 router on Sepolia. An agent's swap burns the input protected token, the adapter swaps the underlying asset between the two vaults, and the output is minted as another protected token for the same owner. Nothing leaves the vaults unprotected, and the adapter holds nothing afterwards.
- **Prices with no outside feed.** [`src/PriceReference.sol`](src/PriceReference.sol) reads a 30-minute average from the Uniswap v3 pool for each pair. It sets the minimum a swap must return and values every payment in USDC for the agent's budget.
- **On the site.** The try-it page has a "Swap on Uniswap" action, and the demo agent's `swap` tool ([`agent/tools.js`](agent/tools.js)) goes through the same adapter.

## What worked well

- The v3 pool's own time-weighted average was enough to build a budget and a swap minimum without any oracle dependency. For a security protocol that wants as few outside parties as possible, that mattered.
- The v3 interfaces are stable enough that the same adapter design carried over to SaucerSwap V2 on Hedera, a v3 fork. Only the router call differs, because that router takes a deadline.

## What was confusing or slow

- Testnet pools are thin. A 30-minute average from a quiet Sepolia pool is cheap to move over several blocks, so the swap minimum and the USDC budget are only as sound as that pool. We document this as a limit of the demo.
- A USDC value needs a direct pool with USDC. We did not route through a third token, so a pair without its own pool cannot be swapped or valued.
- The two router generations differ on the deadline parameter. Writing one adapter interface over both took a second look at which router was deployed where.

## Bugs we hit

None in Uniswap's contracts.

## Gaps in the docs

- One page listing the canonical v3 deployments per testnet (router, quoter, factory) together with which router generation each is would have saved time.
- Guidance on how much observation history a pool needs before a 30-minute average is safe to read, and what a caller should do when it is not there.

## What we wish existed

- A reference "price with a floor" helper: a time-weighted average plus a check that the pool has enough liquidity and history for it to mean something.
- Seeded, reasonably deep pools on Sepolia for the common pairs, so testnet prices behave more like mainnet ones.
