# Boomerang: protected token for agent payments, hackathon spec

@Safi

## Summary

A protected token that carries its owner's spending rules, so a hijacked or tricked agent can lose at most its budget, and anything it does lose to a stranger can be cancelled before the money moves on.

- **Who it protects:** people and businesses that give an AI agent money to spend.
- **Against what:** a stolen agent key, and an agent tricked into paying the wrong party.
- **What the user gives up:** a stranger who is paid cannot re-spend the money until a hold ends, and leaving the system needs a human.
- **Principle:** the agent spends, the human sets the rules. Finality is decided by the owner.

The real asset never moves. It stays in the vault, and only claims on it change hands.

**Protected by default**

- **The thesis:** everything an agent sends to someone untrusted stays protected and can come back. A budget alone only caps a loss. The hold returns it.
- **No plain pay-outs in the core:** a payment never leaves as an ordinary asset on the agent's authority. That idea was considered for merchants and dropped from the core.
- **The budget is a second layer:** it caps how much can be in flight at once, on top of the hold. It adds protection and replaces none.
- **Exceptions are opt-ins:** anything that weakens the default, such as instant pay-outs to a merchant, is switched on by the owner at their own risk.
- **Opting in is loosening:** it needs the owner's approval, waits out a delay, and is announced on-chain so the owner is notified. A thief cannot switch one on quietly.
- **The known cost:** a merchant who will not wait for settlement can be paid at once only from the discretionary budget, and only if the owner has opted in to one. Anything above that small cap, to a seller who is not on the trusted list, still waits out the hold.&#32;

## Scope

The hackathon build covers agent payments only. The same contracts are meant to serve exchanges and personal wallets later.

**Scope**

- **Focus:** agent spending, and agents using DeFi safely through the in-vault swap. That is the main demo.
- **Theft, not commerce:** a theft has a clear victim, so the owner cancels alone and no judge is needed. A disagreement between a buyer and a seller needs someone to rule on it, and this build does not solve that.
- **Merchants:** not protected against a buyer who cancels. Arbitration for merchants can be an opt-in layer later, since judges would slow every payment if they were built in.
- **Other DeFi:** lending and similar protocols each need their own adapter, left for later.
- **One shared vault:** kept. Payments stay ledger entries and unwrap stays the only exit. A vault per person was considered and set aside, because every payment would then release real assets.

**Must build**

- Wrap and unwrap any asset 1:1 into its b-token (ETH to bETH, WETH to bWETH, USDC to bUSDC, any ERC-20), with swaps that never leave the vaults between pairs that have a registered price pool.
- A spending budget for the agent, counted over a time window.
- A trusted list of addresses, set by the owner.
- A hold on payments to strangers, which the owner can cancel.
- Passkey approval for any payment above the budget.
- Rule changes by the owner's keys only.
- A two-agent demo.

**Stretch**

- Replacing a lost key with the passkey, on a delay.
- A monitoring view that lists transfers, holds and budget used.

**Left out**

- Exchange and personal-wallet flows.
- Any DeFi use beyond the one swap route, such as lending or providing liquidity.
- Identity checks at the exit.
- Disputes judged by a third party, and any clawback after the hold ends.

## Actors and keys

Spending takes one key, anything larger takes the passkey, and changing the rules takes two of the three rule keys.

| Key | Held by | Can | Cannot |
| --- | --- | --- | --- |
| Agent key | The agent | Pay from its settled balance, within the budget | Exceed the budget, change any rule, edit the trusted list, unwrap |
| Passkey | The owner, on their own device | Approve a payment above the budget, approve an unwrap, start a key replacement | Change rules on its own |
| Rule keys (three, ideally hardware wallets) | The owner | Change the budget, trusted list and hold length; veto a key replacement | Be replaced instantly |
| Receiver | Another agent or a person | See whether a payment is held or settled; spend it once settled | Forward or unwrap held tokens |
| Upgrade signers | Several people with separate keys | Upgrade the policy code | Touch the vault |

The platform holds no user key and no identity data.

## Components

Two contracts with a hard boundary between them: a vault that never changes and policy code that can.

**Vault**

- Holds the real asset and issues or burns the protected token 1:1.
- Its only other function lets an approved swap adapter exchange one held asset for another in a single transaction. It stays small enough to test exhaustively and formally verify.
- Not upgradable.

**Policy code**

- Holds the logic for budgets, trusted lists, holds, passkey approvals and key replacement.
- Upgradable, but only by several signers with separate keys, so one compromised key cannot change it.
- Proposed: every upgrade waits out a delay, so users can leave before it takes effect.

**Swap adapter**

- Takes one real asset from the vault, trades it on an existing Uniswap pool and returns the proceeds to the vault, all in one transaction.
- Never sends anything to a wallet. The vault checks that it received at least the minimum before the swap counts.
- Kept separate from the vault so the vault's own code stays small.

**The round-trip rule for every adapter**

- **The rule:** whatever an adapter takes out of the vault, value of at least a set minimum comes back in the same transaction, credited to the same owner, or the whole transaction is undone.
- **Who enforces it:** the vault, whatever the adapter's code does. A buggy or hostile adapter is bounded by it, so other teams could write adapters without being trusted.
- **What it covers:** any deposit that returns a receipt token at once, such as a lending deposit, liquid staking, a pool share or a yield vault. The receipt is held for the owner as a protected balance.
- **What it does not cover:** borrowing, where a liquidation can take collateral with no action from the owner. Bridging, where the asset leaves the chain. Withdrawal queues, where the money returns days later in a separate transaction.
- **Bridging is an exit:** it goes through unwrap, with the passkey, and the owner knows the money is leaving protection.
- **Lending is supply-only by default:** an agent can deposit and withdraw in approved markets and can never borrow, because only a borrow can be liquidated. Borrowing is an owner opt-in, capped well below the liquidation point.
- **Proposed:** a cap on how much each adapter may touch.

**Who sets the minimum**

- The vault works out the minimum that must come back. The agent never supplies it, because a hijacked agent would pass zero.
- For a receipt token, the minimum comes from the protocol's own exchange rate, which is fixed by its accounting.
- For a swap, the minimum is a reference price less the owner's slippage setting. The reference must be one that cannot be moved inside a single block: the pool's time-weighted average price, or an independent price feed.
- A price read from the pool during the swap's own transaction is never used, since that is the price an attacker has just pushed.
- An honest agent avoiding ordinary sandwich bots is not the vault's job. A private transaction route handles that. The case covered here is the hijacked agent, where the attacker sends the swap himself.

**Boundary (proposed, not yet finalized)**

- The policy code only answers. It is stateless: its check takes one typed action and returns one of three answers, reject, settle or hold. For an unwrap the answer is yes or no.
- It can never mint tokens, and it can never make the vault release more than is burned.
- A policy bug can therefore wrongly block or allow movements of existing tokens, but it cannot create value or empty the vault.

**What limits the loss if the system itself fails**

This is the answer to "why is your shared vault safer than my own wallet".

- **Who it is for:** funds that have to move. Cold storage stays cold. A hot key is a likely loss with no limit and no recourse, and this design assumes that key is compromised.
- **The vault:** small and never changed, so there is very little in it to get wrong. The target is a few hundred lines, formally verified.
- **The policy:** it can only say yes or no and cannot move funds. A bad policy switches protection off. A thief would still need the owner's key.
- **Upgrades:** they wait out a delay, so an owner can leave before one takes effect.
- **No deposit cap in this build.** Decided: vaults take any amount. Each asset has its own vault, so a bug or a bad token is limited to that vault's holders.
- **A bug bounty:** sized to the funds at risk.
- **What is left, stated plainly:** a bug in the vault itself would affect every holder. That is true of every protocol that pools funds, and it cannot be removed, only shrunk.

## Payment rules

A payment is instant and final only when it is inside the budget and goes to a trusted address. Everything else is either held or needs the owner.

| Payment | Who approves | What the receiver gets | Final |
| --- | --- | --- | --- |
| Within budget, to a trusted address | Agent alone | Settled tokens | Immediately |
| Within budget, to a stranger | Agent alone | Held tokens | When the hold ends without a cancel |
| Above budget, to a trusted address | Agent plus passkey approval | Settled tokens | Immediately |
| Above budget, to a stranger | Agent plus passkey approval | Held tokens | When the hold ends without a cancel |
| Any payment once the budget is used up | Passkey approval, or wait for the window to reset | Nothing until approved | Not applicable |

**Budget**

- The budget is a total over a time window, for example 50 dollars a day, not a limit per payment. There is one budget for all assets, counted in USDC. Other assets are valued at the pool's time-averaged price, the same one swaps use, over a window of about 30 minutes. No outside feed is used.
- The token enforces it. A thousand small payments stop when the total is reached, with nobody watching.
- A per-payment cap can sit on top of it. A cancel returns the money but not the allowance. The amount stays counted as spent until the window resets, so a thief cannot spend, be cancelled and spend again.

**Hold**

- Held tokens cannot be forwarded or unwrapped, so stolen funds stop at the first wallet they reach.
- During the hold the sender's owner can cancel, and the full amount returns, as stablecoins if the receiver swapped it.
- The hold is twelve hours by default, and the owner can change it. A payment keeps the terms it was sent under, so a later rule change or policy upgrade does not alter a hold that is already running. After the hold the payment is final. There is no dispute and no clawback after that point.
- The receiver can read on-chain whether a payment is held or settled, and when the hold ends. A selling agent delivers after settlement, or chooses to accept the risk.

**Settlement**

- Settlement is pulled, never pushed. When the hold ends, the balance simply counts as settled in the receiver's protected account.
- Nobody has to trigger it or pay gas for it, and nothing is sent anywhere, so it cannot fail.
- Taking the plain asset out is the receiver's own unwrap, under the receiver's own rules.

**Watchers**

A watcher answers the case where a theft happens while the owner is asleep or travelling.

- **What it is:** an address the owner appoints to watch held payments and cancel any that look wrong.
- **Its only power is to cancel.** A cancel sends the money back to its owner, so a watcher that goes rogue cannot take anything.
- **Anyone can be a watcher:** the platform's monitoring service, a friend, or the owner's own bot. It is optional, and an owner can appoint more than one.
- **Who can cancel, in full:** the owner, plus any watcher the owner appointed. The agent key cannot.
- **The risk:** a watcher can block honest payments by cancelling them.
- **Limits on that:** the owner can re-send a cancelled payment with the passkey, and that payment is exempt from the watcher. Appointing or removing a watcher is a rule change.
- **The watcher service in this build** applies one fixed rule: cancel any held payment to an address not on the owner's trusted list, before the hold ends. It also cancels any pending unwrap the owner did not tell it to expect, since it cannot tell a stolen passkey from the owner.

**Cancelling many payments at once**

- The case: a thief with the agent key sends a thousand held payments of a few cents each. Cancelling them one by one costs more gas than they are worth.
- Cancel everything since a time: one call reverses every held payment the wallet sent after a time the caller chooses, for example the last hour.
- Cancel everything to one address: one call reverses every held payment the wallet sent to that recipient.
- Who can call them: the same as a single cancel, the owner or an appointed watcher. The agent key cannot.
- The call must cost about the same for a thousand payments as for one, so it cannot loop over each payment.
- How it works (decided): each call records one marker for the sending wallet: the time it was made, the last payment id at that moment, and either the start time (cancel since) or the recipient (cancel to). A payment is cancelled if a marker covers it: sent at or after the start time, or to that recipient, no later than that last id, and still inside its hold when the marker was made. Payments sent later are never covered.
- The receiver's side: wherever the token reads a payment for the receiver (balance, held balance, status, settling), a covered payment counts as cancelled. The receiver can never settle or spend it, and nothing the receiver does can undo a marker.
- The sender's side: the money counts in the sender's balance at once. It becomes spendable as the token sweeps the wallet's own payments that are still in hold: each spend does a few steps, and anyone (the watcher service, the owner's app) can call `sweep` to do more. The sweep is the only part that grows with the number of payments, only with those still inside one hold, and only after a batch cancel. A wallet that never batch cancels pays about one step per spend.
- A marker made by a watcher skips payments the owner approved with the passkey, the same as a single cancel.
- Like a single cancel, it returns the money, not the budget.

**Passkey approvals**

- The case: people approve without reading, and a hacked app can show one payment while asking for a signature on another.
- An approval names one exact recipient and one exact amount. A payment that differs in either fails on-chain, and the approval cannot be reused.
- The prompt shows the recipient's name from the trusted list instead of a raw address, so a wrong recipient stands out.
- If the owner is fooled anyway, a payment to a stranger is still held, and the owner or a watcher can cancel it.

**Which assets can be protected**

- Any asset can be wrapped. Anyone can create the vault for a new asset from the factory. Swaps work only between pairs with a registered price pool.
- Why: a token that charges a fee on transfer, or changes its balance by itself, breaks the one-to-one backing. A deposit of 100 could arrive as 98 while 100 protected tokens are issued.

**What ordinary wallets see**

- An ordinary wallet asks a token for one balance and cannot tell held from settled.
- The balance reported to wallets is the settled, spendable amount only, so a wallet never shows money that would fail to move.
- Held payments, with the time left on each hold, are shown on the project's own page. That is the monitoring view, still a stretch goal.

**Trusted list**

- The list belongs to the sender. Only the rule keys can edit it, never the agent.

**After settlement**

- Settled tokens fall under the receiver's own rules. The protection travels with the money.

**Approvals and permits**

- Protected tokens have no approve function and no permit function. A call to either fails.
- The budget is the only way to let another key spend. It names the agent key, an amount per period and an expiry.
- After the expiry the agent key can do nothing, not even with the passkey: no payment, over the budget or within it, and no swap. The owner sets a new budget to start it again.
- Only the rule keys can set or change a budget. The spending key cannot grant one, so a single phished signature cannot hand over the balance.
- Balances and transfer events stay standard, so wallets and explorers can still display the token. It is deliberately not a full ERC-20.
- Nothing is lost for DeFi. Outside protocols reach funds only through an adapter, where the vault approves the real asset for the exact amount inside one transaction.

**New sellers and the discretionary budget (opt-in)**

This is the answer to an agent paying a few cents for an API call from a seller it has never met.

- **Known sellers first:** most of an agent's spending goes to sellers on the trusted list, and those payments are instant and final.
- **A discretionary budget for new sellers:** the owner can opt in to a small budget the agent may spend at once on sellers it has just found. The payment is final, so the seller does not wait.
- **The worst case:** the discretionary budget, and no more. It never reaches the main balance, and the owner chose its size.
- **Review queue:** every new seller the agent pays is put up for the owner's review. Approving one moves it to the trusted list, through the normal rule change.
- **Refill on review:** the discretionary budget does not refill by the clock. It refills when the owner clears the review queue. A hijacker gets it once, and a pile of unfamiliar sellers waiting for review is itself the alarm.
- **It is an exception:** this weakens the default, so switching it on needs the owner's approval, a delay and an on-chain notice, like any loosening.
- **Proposed build route:** x402 sellers expect plain USDC, which as understood is paid through a signed transfer authorisation that protected tokens do not support. The simplest route is a small float of plain USDC, equal to the discretionary budget, that the agent pays from in the normal way. The vault tops it up only when the owner clears the review queue, so each top-up happens on an owner action. Check the x402 specification before building this.

**Verified merchants are the main road**

- **The main road:** a verified merchant accepts protected tokens and sits on the owner's trusted list. It is paid instantly and finally, with no hold.
- **What the merchant gains:** its takings arrive under its own rules, so they are protected too.
- **The side door:** the capped discretionary budget covers every seller who is not verified yet.
- **The accepted risk:** the discretionary budget can be drained once by a hijacked agent. The owner chose its size, and it does not refill until the queue is cleared.
- **What the review shows:** each entry tells the owner that the agent spent from the discretionary budget, how much, and to whom, and asks whether it was fine.
- **Still to solve:** who verifies merchants, and how the first ones are persuaded to accept protected tokens. A list of merchant names, for example ENS names, is one way to hold the verified set.

## Swaps inside the vault

Protected tokens can be swapped for other protected tokens without anything being unwrapped. Each one is a 1:1 claim on a real asset held in the vault.

1. The agent asks to swap protected ETH for protected USDC.
2. The swap adapter takes the real ETH from the vault and trades it on the existing Uniswap pool.
3. The real USDC goes straight back into the vault, never to a wallet.
4. The protected ETH is burned and protected USDC is issued to the same wallet.

All four steps happen in one transaction. If any step fails, nothing changes.

**Rules**

- The output always goes to the wallet that held the input, as protected tokens under the same rules.
- Only approved pairs can be swapped, through one approved pool for the hackathon.
- A slippage cap applies. The swap fails if the vault would receive less than the minimum.
- Settled tokens can be swapped into any approved pair. Held tokens can be swapped once, in place, only into a stablecoin from a list fixed by the protocol, and the result stays held.
- A swap is not an exit. Sending the output to anyone still meets the budget, the hold and the passkey.

**In this build**

- The swap counts against the agent key's budget, valued in USDC like a payment.
- The adapter trades on the pool the price reference has registered for the pair, the same pool the minimum is read from, through Uniswap's router. Native ETH is wrapped to WETH for the pool and unwrapped on the way back.
- Holds cannot yet be swapped: a swap takes only the settled balance.
- A registered owner swapping from its own wallet would need the passkey, which the swap does not take yet. The agent key swaps.

**Why it matters**

- Reversible-token designs cannot be used with pools, because a pool assumes every transfer is instant and final. Here the pool only ever sees ordinary assets.
- Swaps use Uniswap's existing liquidity, so no new pools need funding.
- An owner can move from a volatile asset to a stablecoin at once, without waiting on any hold.

## Rule changes, key replacement and unwrapping

These three actions are where a thief would go next, so each needs more than the agent key.

**Rule changes**

- Changing the budget, the trusted list or the hold length needs two of the three rule keys. The check is n of m signatures, set to two of three for this build, so one stolen rule key changes nothing and one lost rule key does not lock the owner out.
- A change that loosens protection waits out a delay and is announced on-chain, so the owner is notified. A change that tightens it applies at once.

**Key replacement (stretch)**

- The owner's passkey starts the replacement of a lost rule key.
- The replacement stays pending for a delay. Seven days is the suggested length.
- Either surviving rule key can veto it during that time.
- A thief with the passkey is cancelled, and an honest owner only waits.

**Unwrapping**

- Unwrapping is the only exit to the real asset, so it is the most guarded action.
- Only settled tokens can be unwrapped.
- It needs the owner's passkey approval. The agent key alone can never unwrap. An unwrap also waits out one fixed delay. The pending unwrap is announced on-chain, and a rule key or a watcher can cancel it, which leaves the tokens settled where they were. This closes the case of a stolen passkey taking every settled token at once. An honest owner who needs out of a falling asset can still swap to a stablecoin inside the vault at once, so the delay costs them only time. For the build there is no setting: the delay is the same for everyone, with twelve hours suggested and not yet confirmed. Later: each owner sets their own delay, and shortening it counts as loosening, so it needs the rule keys and a wait.

## Rules that must always hold

Each of these nineteen rules should become a test before the code it covers is written. Rules 1 and 15 are the two to protect at all costs: together they mean no adapter and no key can take value out of the vault.

1. The protected supply of each asset always equals the amount of that asset held in the vault, including straight after a swap.
2. Spending signed by the agent key alone never exceeds the budget in any window.
3. No payment above the budget completes without a valid passkey approval.
4. A passkey approval names one exact recipient and amount, works once, and cannot be replayed or altered.
5. Held tokens can never be transferred or unwrapped. They can be swapped once, only into a listed stablecoin, and the result stays held with the same cancel right and end time.
6. A cancel during the hold returns the full held amount to the sender, in the asset it is then held in. A cancel after the hold always fails.
7. The agent key can never change the budget, the trusted list, the hold length or any key.
8. No unwrap happens without the owner's approval, and never of held tokens.
9. The policy code can never mint tokens or release the asset. Only the vault mints and burns, and only on a wrap, an unwrap or an adapter round trip.
10. A key replacement never completes before its delay has passed, or after a veto.
11. The output of a swap is always issued to the wallet that held the input, never to another address.
12. A swap fails if the pair or pool is not approved, or if the vault would receive less than the minimum.
13. No adapter holds funds after a transaction ends.
14. No approve or permit call ever succeeds. The only spending right a key other than the owner's can hold is a budget set by the rule keys.
15. Round trip: whatever any adapter takes out of the vault, at least the set minimum value returns in the same transaction, credited to the same owner, or the transaction reverts. The vault enforces this, not the adapter.
16. An agent key can never open a position that can be liquidated. Borrowing exists only where the owner has opted in, within the cap the owner set.
17. The minimum in rule 15 is always computed by the vault, from a price that cannot be moved within one block. No value supplied by the agent can lower it.
18. Instant, final payments to sellers outside the trusted list never exceed the discretionary budget, which is zero unless the owner opted in and refills only when the owner clears the review queue.
19. A watcher can do exactly one thing: cancel a held payment, which returns the money to its sender. No call by a watcher ever moves funds anywhere else, changes a rule or touches a settled balance.

## Demo flow

The demo shows each kind of honest payment and one honest swap, then four attacks that fail, one of them stopped by the watcher while the owner is away.

1. The owner wraps funds, sets a daily budget, adds Agent B to the trusted list, appoints a watcher and opts in to a small discretionary budget.
2. Agent A pays Agent B within the budget. It settles instantly and is final.
3. Agent A pays an unknown seller within the budget. The seller sees held tokens, and they settle when the shortened demo hold ends.
4. Agent A swaps protected ETH for protected USDC through the approved pool. The USDC arrives in the same wallet, still protected.
5. Agent A pays a new API seller from the discretionary budget. The payment is instant, and an entry appears in the owner's review queue with the amount and the seller.
6. Agent A is hijacked and tries to send everything to the attacker. The payment is above the budget and fails without the passkey.
7. The attacker switches to many small payments while the owner is asleep. The budget runs out and the rest fail. What got through is held in the attacker's wallet, the watcher cancels it without the owner, and the funds return.
8. The attacker tries to add itself to the trusted list, then to unwrap. Both fail.
9. The attacker tries to swap the agent's protected ETH into a junk token it controls. The pair is not approved and the swap fails.

Closing line for the video: the same contracts protect exchanges and personal wallets. For the setup question: the friction sits only where a thief would go. Day to day the agent pays alone, and the heavy part is a one-time setup plus rare actions such as unwrapping.

Evidence to cite in the video: [Real AI Agents with Fake Memories](https://arxiv.org/abs/2503.16248v3), a Princeton paper. It shows that injected prompts or corrupted memory make Web3 agents send funds to attackers, and that prompt-level defences are not enough. That is the case for enforcing limits on-chain instead of trusting the agent.

**The Binance hack (motivation for the demo)**

- What happened: on 29 October 2026 about 6.3 billion dollars left Binance's hot wallets, mostly on Ethereum and Bitcoin. It is the largest crypto theft on record. This is Binance, not Bybit, whose 1.5 billion dollar hack was in February 2025.
- How they got in, by Binance's own first report: a fake job interview, in which an engineer was told to download a coding assignment that carried malware onto his work computer. The malware was new and security tools missed it. The attackers then used a compromised internal AI tool to reach the wallet systems.
- What was saved: about 2.85 billion dollars was frozen, and Binance covered the rest from its own reserves.
- Why it matters here: an AI tool with access to wallets was the path to the money, and only the freezable part came back. The demo's claim is that limits on the asset hold even when the tool and the keys are compromised.
- Sources: [CNBC, 3 November 2026](https://www.cnbc.com/2026/11/03/binance-co-ceo-teng-says-hackers-used-fake-job-interviews-to-steal-6point3-billion-in-crypto.html) and [Crypto Briefing](https://cryptobriefing.com/binance-attacker-compromised-computer-ai-tool/). Read Binance's report before quoting details on a slide.

How the demo is built: the scenarios are staged and the transactions are real. A scripted agent and a bare interface drive real transactions against the deployed contracts, with the transaction hash shown beside each step. The watcher is a small event listener with one rule, cancel any held payment to an unlisted address. A shortened hold is stated on screen, and anything mocked is named.

**The open key challenge**

- The project is named Boomerang. The line that goes with it: even with a stolen key, the money comes back.
- The idea: publish the agent's private key in the README and on the demo page, on testnet, with the invitation "here is the agent's key, try to drain the wallet".
- Why it sets the project apart: for the other agent-wallet entries a leaked key is the end. Here it is the claim being tested, and a judge can test it themselves.
- What an attacker with the key can do: spend up to the budget, see payments to strangers held and then cancelled, and have an unwrap refused.
- The page shows a live count: attempts made, and funds lost.

What has to be true for the count to stay at zero:

- Gas: the agent's account must not hold plain ETH that the key can send away. Use a relayer or an automatic top-up.
- The watcher stays running, with its own gas, or held payments settle.
- The discretionary budget is off for this wallet, since it pays out instantly and finally.
- Batch cancel works, because strangers will send many small payments.
- Swaps are the open risk. A key holder can swap back and forth and lose value to fees and price movement on every round, inside the slippage limit. Either the challenge wallet has no swap right, or the swap cap listed under open decisions is settled first.
- The budget can still be used up by attackers, which stops the honest agent until the window resets. That is a nuisance, not a loss, and the page should say so.

## Open decisions and risks

Most points below were settled by the build; each says what the code does. Four are still open: the owner's own cancel, a lost passkey, the real upgrade signers and an identity check at the exit.

- [x] **Where the agent's money sits.** Decided: a spending right over the owner's balance. The agent key holds nothing of its own. Each payment it makes is taken from the owner's settled balance and counted against the budget the rule keys set (`Policy.spend`).
- [x] **Where the spent counter lives.** Decided: in the policy. `spend` both answers and counts, and only a protected token can call it. `check` answers without counting, for unwraps.
- [x] **What a plain `transfer` does.** Decided: the same as `pay`. It goes through the policy and can be held, so a wallet or contract calling `transfer` gets the same protection.
- [ ] **Who can cancel a held payment.** Decided: the owner, plus any watcher the owner appoints. A payment the owner approved with the passkey can only be cancelled by the owner. As built, the owner cancels with its own key alone, with no passkey or rule key. Still open: whether that is enough.
- [x] **Passkey checks on-chain.** Decided: this build uses the fallback, an ordinary second key standing in for the passkey. It runs on any EVM chain. P-256 verification needs the Osaka EVM, and the `verifyPasskey` interface is kept so the real check can replace it later.
- [x] **Hold length and budget defaults.** Decided: the hold is twelve hours by default (`DEFAULT_HOLD_LENGTH`), and the owner can change it. The demo shortens it to three minutes. There is no default budget: an agent key can spend nothing until the rule keys set one. The demo sets 100 dollars a day on Sepolia and 1 dollar a day on Hedera.
- [x] **One budget or one per asset.** Decided: one budget counted in USDC, priced from the pool's time-averaged price over 30 minutes. A quiet testnet pool gives a thin average, so say so in the demo.
- [x] **Limits on swapping.** Decided: a swap counts against the same budget as a payment, at its value in USDC, and needs its own `canSwap` right and an approved pair. A hijacked agent can lose at most the budget to fees and slippage.
- [x] **What coordinates the two vaults in a swap.** Decided: the source vault. It burns, sends to the adapter, then asks the receiving vault to credit what arrived (`receiveFor`), and reverts unless at least the minimum came back to the same owner. Only another vault from the same factory can call `receiveFor`.
- [x] **How a held payment carries its hold into the other vault.** Decided for this build: it does not. A held balance cannot be swapped at all. The one swap into a stablecoin during a hold is not built.
- [x] **Who approves the adapter, pairs and pools.** Decided: fixed at deployment. The factory's adapters and the price reference's pools never change; a new one means a new factory. Each owner approves the pairs its agent may swap, with the rule keys.
- [ ] **A lost passkey.** Not built. The registry replaces a rule key with the passkey, after a delay and open to veto, but nothing replaces a lost passkey. Most likely the three rule keys, with a longer delay.
- [x] **Sellers waiting on the hold.** Decided: the owner can opt in to a small discretionary budget that pays sellers outside the trusted list at once. It is zero by default and refills only when the owner reviews (invariant 18). Beyond it, a new seller's first payment is held.
- [ ] **Upgrade signers.** The build: `UpgradeTimelock` takes them as constructor arguments and refuses a threshold below two. The deploy scripts use two of three keys derived from the deployer's, with a two-day delay, longer than the 12-hour unwrap delay. That is a testnet stand-in. Still open: who the real signers are, each holding their own key.
- [x] **Unwrap delay.** Decided: twelve hours (`UNWRAP_DELAY`), the same for everyone in this build.
- [ ] **Identity check at the exit.** Wanted later as a middle ground, and left out of this build. If added, use an outside verification provider so no documents are held, and close the abuse case where a fake dispute freezes a rival's funds.
- [x] **Target chain.** Decided: two deployments. Sepolia for the main build, ENS and Uniswap. Hedera testnet for the guardian agent, swapping through SaucerSwap.
- [x] **Uniswap prize requirements.** Decided: a public repo, a FEEDBACK.md file, the Uniswap feedback form with a link to it, and a README pointing to the contracts and lines that use Uniswap.

**One vault per asset**

This replaces the single shared vault described under Components. The earlier sections and the diagrams still describe one vault and need updating.

- Each token gets its own vault: one for ETH, one for USDC, and one for any token added later. A vault holds only its asset and tracks only that asset's protected balances.
- Inside a vault nothing changes. A payment is still a ledger entry, so hold and cancel work as designed.
- Vaults come from a factory with fixed code, one per token. Nobody can supply their own vault logic, and there is exactly one vault for each token, at an address anyone can look up.
- Why: isolation instead of a gatekeeper. Anyone can wrap any token, and a bad or frozen token can only hurt the people who chose to hold it. It also limits an issuer freeze to that asset's vault.
- For the hackathon: anyone can create a vault for any asset, with no cap. Native ETH (bETH) and WETH (bWETH) are separate vaults.

What changes because of it:

- A swap now leaves one vault and lands in another. The round-trip rule becomes: what leaves the first vault must arrive in the second, in the same transaction, credited to the same owner, or everything reverts. Rule 1 holds per vault.
- Coordinating the two vaults: the sending vault does it. It hands the asset to the adapter, then asks the receiving vault to measure what arrived and credit the owner, and checks that amount against the minimum.
- A held payment swapped to a stablecoin must carry its hold, its cancel right and its end time into the other vault.

**Potential attack vector: a hostile token**

- The attack: someone creates a token they control, gets a vault for it from the factory, and gets a victim's agent to swap good assets into it. The victim's ETH or USDC goes into a pool the attacker controls, and a worthless token comes back.
- What a hostile token's own code can do: call back into a vault in the middle of a transaction, lie about balances, take a fee on the way in, refuse transfers so that an unwrap or a cancel fails, freeze the vault's address, or burn all the gas.
- Who it can hurt: with one vault per asset, the holders of that token, in that token's vault.
- What stands in the way of the swap: the agent key can only swap into assets on the owner's own list, and adding to that list is a loosening, so it needs two of the three rule keys, a delay and an on-chain notice.
- What each vault must do: update its books before any outside call, lock against a second call while one is in progress, and measure what actually arrived instead of trusting what the token reports. In a swap, the good asset's side finishes its books before the unknown token's code runs.
- Test: the fuzzer includes a hostile token that tries each of these on every transfer.
- Possible in the hackathon build, since anyone can create a vault for any token. The answer for a judge: a hostile token only gets its own isolated vault, and only the people who chose to wrap it are exposed.

**Future work: payment channels**

Not part of the hackathon build.

- The idea: an agent opens a channel with a merchant or another agent once, capped by its budget. It then pays per call with signed vouchers off-chain, and the receiver settles once on-chain.
- What it solves: the x402 question of many tiny payments, each costing gas. It may replace the plain-USDC float, which was only a proposed route.
- Agent to agent: both sides hold protected tokens, so a channel opens and settles as ledger entries inside the asset's vault.
- The worst case: one channel's deposit. A settlement to a receiver who is not on the trusted list still lands held.
- The rule that keeps it safe: a voucher is a signed authorisation from the agent key, which is the kind of thing the design removed along with approve and permit. So each voucher is tied to one channel, one counterparty and a cap, and is worth nothing anywhere else.
- Still to work out: how a channel's deposit counts against the budget, whether the owner or a watcher can close a channel early, and what a cancel returns once vouchers have been signed.

**Sponsor prizes and stretch goals**

The plan is finalist first. Submissions close on Sunday 6 December at 12:00 pm EST, which is 10 PM in Lahore.

- **Update**, after the sponsor prize pages were published. The three partner prizes to select on the form are Uniswap, ENS and Hedera, which is the maximum allowed.
- **Main chain: Sepolia (proposed).** ENS requires names on Sepolia or mainnet, and Uniswap runs there too, so one chain covers both.
- **Uniswap, Build with Uniswap, 3,000 dollars, three ranked places.** Any part of the stack counts, including the v2, v3 or v4 AMM, so the swap adapter qualifies with no design change and no v4 hook. Required: a public repo, a FEEDBACK.md file, the Uniswap Developer Feedback Form completed with a link to that file, and a README that points to the contracts and lines of code that use Uniswap.
- **ENS, Best Integration of AI Agents with ENSv2, 5,000 dollars, four ranked places.** Required: ENS must visibly improve the agent's identity or discoverability and not be cosmetic, names registered on Sepolia or mainnet that resolve, a working demo with no hard-coded values, and a link to a live demo, since a video alone does not qualify.
- **The ENS plan, in order of effort:** the trusted list by name, resolved live. Then the owner's name lists the agent's and watcher's accounts with signed consent, under ENSIP-28, so anyone can check who an agent answers to. Then the agent reads a seller's payment-preference record, under ENSIP-31, to see whether the seller takes protected tokens. Both ENSIPs are drafts.
- **Hedera, Smartest DeFi Agent, 7,000 dollars, three ranked places.** This replaces the x402 track as the Hedera stretch goal. Required: an AI agent that decides on and executes at least one DeFi action on Hedera, a README covering how the agent decides, and a demo video showing the decision and the action. Extra points go to guardrails such as spending limits and human approval, reacting to on-chain events, a decision audit trail, and multiple agents. It is judged on how smart and useful the agent is, so guardrails alone will not place. Confirmed on 3 December in the event Discord: asked whether an agent cancelling a suspicious payment in a protocol on Hedera counts as the DeFi action, jaycool answered "Yes, definitely". Safi decided the same day to go for the Hedera prize, with the guardian agent as the entry.
- **The Hedera plan:** a second deployment on Hedera, the swap adapter pointed at SaucerSwap, and one real decision-making agent. The cutoff stands: start only if everything else is built and the safe recording is done by Saturday night.
- **The watcher: a fixed rule as the floor, with a guardian agent on top (under consideration).** The rule still cancels any held payment to an unlisted address. The agent can cancel or flag more than the rule does and never less, so a fooled agent cannot lose money. It reads numbers and addresses only, never free text an attacker can write. This replaces the statistical scorer as the stretch goal.

**Custodian question (parked).** No platform key can move user funds, and a watcher can only cancel, which sends money back to its owner. Safi's view is that the exposure comes from the contracts being upgradable: the policy answers yes or no to an unwrap, so a bad upgrade could refuse everyone, which is a power to freeze. One idea, not adopted: an exit the policy can never block, so an owner with the passkey can always unwrap settled funds, perhaps after a delay. Whether any of this makes the platform a custodian is a question for a lawyer.

## Under consideration

Two audit points are open, and of the 50 objections raised earlier, 27 are answered by the current design, 18 are partly answered, 2 are open, 1 is accepted as a known limit and 2 are outside the hackathon scope.

**Where an auditor would look first**

| Point | Risk | Current position | Status |
| --- | --- | --- | --- |
| Swap adapter | It is the only code that moves real assets out of the vault, so a bug there affects every holder | The vault checks the minimum received, the adapter holds nothing after a transaction, and one pair and pool are fixed for the hackathon | Open |
| Policy upgrade keys | Compromised signers could push policy code that approves every transfer | `UpgradeTimelock`: a threshold of at least two signers, and a delay before an upgrade runs. Its only state is the policy address; it has no call into a vault or a token. Signers are not chosen | Partly |
| Price reference | A dollar budget and a slippage cap both trust a price, and prices can be manipulated | Decided: the pool's time-averaged price over about 30 minutes, with no outside feed. The vault uses it for the swap minimum, less the owner's slippage setting, and for valuing the budget in USDC. A thinly traded pool is easier to move, which is a known limit on testnet | Answered |

**Thresholds**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 1 | A thief sends many transfers just under the threshold | Answered | The budget is a total over a time window, not a limit per payment |
| 2 | Limits in token units ignore price swings, and limits in dollars need an oracle | Answered | One budget in USDC, valued at the pool's time-averaged price |
| 3 | A thief with the key raises the threshold | Answered | Rule changes need two of the three rule keys. The agent key can change nothing |
| 4 | Limits are bypassed by splitting funds across fresh addresses | Answered | The budget counts total outflow whoever receives it, and strangers receive held tokens |
| 5 | Too low and every payment is slow, too high and it protects nothing | Partly | The owner sets it and the passkey covers anything above. Defaults are not set |

**Monitoring**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 6 | It only helps if the owner is watching | Partly | The budget needs nobody watching, and an appointed watcher can cancel while the owner is away |
| 7 | The alert channel may be compromised with the wallet | Partly | Limits do not depend on alerts. Noticing in time to cancel does |
| 8 | Too many alerts and people ignore them | Out of scope | The monitoring view is a stretch goal |
| 9 | A monitoring server is a central point of failure | Answered | Nothing relies on one. All rules are enforced on-chain |
| 10 | Showing all transfers exposes users' activity | Accepted | Budgets and trusted lists are readable on-chain. Admitted as a known limit, and privacy is later work |

**Unwrapping**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 11 | A thief unwraps to the plain asset and leaves | Answered | Unwrapping needs the owner's passkey and works only on settled tokens |
| 12 | A guarded unwrap traps the owner in a market crash | Answered | The owner can swap to a stablecoin inside the vault at once, including tokens still in a hold |
| 13 | The vault holds all the real assets, making it one huge target | Partly | One vault per asset, each minimal, fixed and meant to be formally verified. A bug or bad token is limited to that asset's vault. There is no deposit cap in this build |
| 14 | A bug in the vault loses everyone's funds at once | Partly | Same as 13. The swap adapter adds new surface |

**Cancelling and disputes**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 15 | Who decides a dispute, and why trust them | Answered | Nobody. The sender's owner can cancel during the hold, and the payment is final afterwards |
| 16 | Pay for something, then claim theft to get the money back | Answered | The receiver sees held or settled on-chain and delivers after settlement |
| 17 | Disputes used to freeze a rival's funds | Answered | Only the sender can cancel, and only their own payment during its hold |
| 18 | Bribed or colluding arbitrators | Answered | There are none |
| 19 | What evidence proves a theft | Answered | None is needed |
| 20 | Stolen tokens pass through several wallets, so which innocent holder loses | Answered | Held tokens cannot move, so they stop at the first wallet |
| 21 | Tokens swapped inside a pool can no longer be traced | Answered | Held tokens can only become a listed stablecoin that stays held, and swap output returns to the same wallet |
| 22 | How long is the window | Answered | Twelve hours by default, and the owner can change it |
| 23 | Who pays arbitration costs | Answered | There is no arbitration |

**Trust in the platform**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 24 | An admin key can move everyone's money | Partly | No platform key can move user funds. Upgrade signers could still approve bad policy code |
| 25 | Upgradable contracts mean the rules can change later | Partly | The vault never upgrades. Policy upgrades need several signers and a proposed delay |
| 26 | If the company disappears, funds are stuck | Partly | Unwrapping needs only the owner's passkey and no platform server. To be confirmed in the build |
| 27 | A government can order funds seized or frozen | Partly | No key exists over user funds. Upgrade signers could be compelled |
| 28 | The platform may count as a custodian or money transmitter | Open | Parked. No platform key moves funds, but upgradable contracts could be read as control. Needs legal advice. See the custodian note above |

**Adoption**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 29 | No exchange, lender or merchant accepts a reversible token | Partly | Swaps run inside the vault, so the pool only sees ordinary assets. Lending and liquidity need their own adapters later |
| 30 | Every asset splits into two versions, dividing liquidity | Answered | There are no pools of protected tokens. Swaps use existing liquidity |
| 31 | Pending balances break protocols that assume instant transfers | Answered | Protocols never hold protected tokens |
| 32 | Wallets and explorers will not display held balances | Answered | Wallets are told the spendable balance only. Held payments show on the project's own page, which is a stretch goal |
| 33 | Exchanges already have internal controls | Out of scope | The hackathon covers agents only |
| 34 | Most people will not wrap until after they have been robbed | Answered | Agents are the answer. An owner sets the protection up before handing money to an agent, not after a theft |
| 35 | Higher gas costs on every transfer | Open | Not measured. Measure it during the build and quote the real number |

**Keys and approvals**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 36 | Three keys on one device give no real protection | Partly | Hardware wallets are recommended. The contract cannot enforce it |
| 37 | Lost keys lock the owner out | Partly | The passkey starts a replacement, on a delay, with a veto. This is a stretch goal |
| 38 | Guardians can collude or be tricked | Answered | There are no outside guardians. All keys are the owner's own |
| 39 | People approve whatever they are shown without checking | Answered | An approval names one exact recipient and amount, and the prompt shows the trusted-list name instead of an address |
| 40 | A hacked interface shows one transfer and signs another | Partly | A payment to a stranger is still held and can be cancelled, even when the passkey approved it |

**Attacks outside key theft**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 41 | The owner is tricked into approving the theft | Partly | Same as 40. A proposed delay on loosening rules covers tricked rule changes |
| 42 | A malicious token approval drains funds without a transfer by the owner | Answered | Protected tokens have no approve or permit function. The budget is the only delegation, and only the rule keys can set it |
| 43 | Physical coercion of the owner | Partly | Holds and delays buy time. Not solved |
| 44 | Attackers front-run a cancel | Answered | Held tokens cannot move, so there is nothing to race for |
| 45 | Network congestion stops a cancel landing in time | Partly | A hold of hours leaves room. Severe congestion is still a risk |

**Agents**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 46 | Agents need fast, frequent payments, and delays break them | Partly | Within the budget and to a trusted address, payment is instant and final. New sellers wait out the hold |
| 47 | An agent cannot collect three signatures | Answered | The agent key alone pays within the budget. The passkey covers the rest |
| 48 | A hijacked agent stays under the limit forever, draining slowly | Partly | The loss is capped at one budget per window, and payments to strangers can be cancelled. It repeats until the owner notices |

**Judges**

| # | Objection | Status | Answer or current position |
| --- | --- | --- | --- |
| 49 | How is this different from ERC-20R or a Safe with a timelock | Answered | Against ERC-20R: no judges, a hold that stops at one hop, and swaps inside the vault. Against a Safe with modules: money that has left can still come back, the top keys cannot drain everything in one transaction, and the vault itself bounds what any call can cost |
| 50 | Why a token rather than a wallet feature | Answered | It protects both ends of a payment, and the protection passes to whoever is paid |

**Edge cases for held payments**

Sixteen cases were raised. Eleven are answered, four are partly answered and one, the spam case, is accepted as a nuisance. None are open.

| # | Edge case | Status | Answer or current position |
| --- | --- | --- | --- |
| 1 | Someone has to trigger settlement when the hold ends, and pay the gas | Answered | Settlement is pulled. The balance counts as settled once the time passes |
| 2 | The receiver's address cannot take the plain asset, so a pay-out fails and funds are stuck | Answered | Nothing is pushed. The receiver unwraps when they choose |
| 3 | A cancel sent in the final minute races the end of the hold, and a thief clogs the network to win | Partly | Nothing is built for it. A watcher cancels within seconds of a bad payment, and twelve hours leaves room. Stated as a known risk under severe congestion |
| 4 | The owner is unreachable for longer than the hold, so the theft settles | Partly | An appointed watcher can cancel while the owner is away. Without one, the theft still settles |
| 5 | A thousand tiny held payments cost more gas to cancel than they are worth | Answered | One call cancels everything held since a given time, and another cancels everything to one recipient |
| 6 | Who can cancel. The agent key could cancel honest payments, and the passkey needs a human awake | Answered | The owner, plus any watcher the owner appoints, with cancel-only power. The agent key cannot cancel |
| 7 | A cancelled payment restores the budget, so a thief loops forever | Answered | A cancel returns the money, and the allowance stays spent until the window resets |
| 8 | A large payment is split into small ones to use an instant path | Answered | There is no instant path to strangers in the core. Every payment to a stranger is held, whatever its size |
| 9 | The budget runs out mid-task | Answered | Further payments fail until the window resets or the passkey approves |
| 10 | Limits in dollars need a price, and limits in tokens drift with the market | Answered | One budget in USDC, valued at the pool's time-averaged price |
| 11 | A seller delivers before settlement and is then cancelled on | Partly | Held or settled is readable on-chain, so delivering early is the seller's choice |
| 12 | The receiver has a protected account too. Does the money settle as plain or protected | Answered | Always into the protected balance |
| 13 | Unwanted held payments are sent to someone as spam, then cancelled | Accepted | No funds are at risk. Left as a known nuisance, and nothing is built for it |
| 14 | A merchant's refund arrives from a stranger address, so it lands held | Partly | It only delays when the owner can re-spend it |
| 15 | A rule change or policy upgrade lands in the middle of a hold | Answered | A payment keeps the terms it was sent under |
| 16 | Tokens that charge a fee on transfer, or change balance on their own, break the 1:1 accounting | Partly | The vault measures what actually arrives and never credits more than it received, so a fee-charging token is credited less. A token that changes balances on its own can still break its own vault, and only that vault |

**Pinned: governance and disputes, to revisit**

Notes taken while reading the Stanford ERC-20R paper. Nothing here is decided.

- The paper's premise: a victim requests a freeze, and a governance contract run by judges freezes the assets and later rules on reversal.
- First reaction: not keen on a governance contract. The person holding the tokens should keep control of them.
- Second thought: governance may be acceptable if it only acts inside a dispute window.
- Aim: whatever mechanism is chosen has to feel seamless, the way the in-vault swap does.
- A difference to carry into the pitch: here the owner decides which assets and contracts a swap may touch, so tokens never meet an unknown contract. The paper has no control of that kind.
- This reopens the current rule that there are no disputes after the hold. Revisit after finishing the paper.

**Pinned: swapping held tokens into stablecoins**

Adopted. Held tokens still cannot leave the wallet, but the receiver may swap them in place into a stablecoin.

- **The rule:** held tokens can be swapped only into a short list of stablecoins. The protocol fixes that list. Neither the sender nor the receiver can change it.
- **The hold carries over:** the stablecoins stay held in the same wallet, with the sender's cancel right attached and the same end time.
- **One swap only:** a single swap per held payment, with a slippage cap, so value cannot be bled by trading back and forth.
- **What a cancel returns:** the stablecoins, not the original asset. The victim gets the dollar value back and may miss a later price rise. That is accepted as better than losing everything.
- **Why a fixed list:** a sender cannot attach hostile rules to a payment, and a receiver who expects a cancel cannot dump the funds into a crashing or worthless token.
- **Why allow it at all:** a receiver holding a falling asset is not trapped for the length of the hold.
- **The stolen-money chain it avoids:** in the Stanford design, tokens stay spendable during the dispute window, so an attacker can pay honest sellers with stolen funds and have the clawback land on them. Here held tokens never reach a third party.

The swap rules, the hold rules, rules 5 and 6 in the rules that must always hold, and objections 12 and 21 now reflect this.

Prior work to read before building: Reading list
