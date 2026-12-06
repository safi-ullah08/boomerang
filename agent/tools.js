// The agent's five tools for spending from a Boomerang wallet, as plain functions. They run in Node and in a browser:
// no fs, no process. `mcp.js` serves them over MCP; the agent (#53) and the try-it page (#58) call them directly.
//
// There is deliberately no tool to cancel, unwrap, change a rule or touch the watcher: a fooled agent must not be
// able to be talked into standing the defence down. The key stays inside `wallet` and never appears in a result.
import { BaseError, getAddress, isAddress, parseAbi, parseEventLogs, zeroAddress } from 'viem';
import { normalize } from 'viem/ens';

export const TOKEN_ABI = parseAbi([
  'function pay(address to, uint256 amount) returns (uint256 id)',
  'function swap(address toAsset, uint256 amount) returns (uint256 amountOut)',
  'function balanceOf(address account) view returns (uint256)',
  'function statusOf(uint256 id) view returns (uint8)',
  'event PaymentSettled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount)',
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
  'event Swapped(address indexed owner, address indexed toAsset, uint256 amountIn, uint256 amountOut)',
  'error NotAgentKey()',
  'error Rejected()',
  'error OverBudget()',
  'error InsufficientSettled()',
  'error BalanceIsHeld()',
]);
export const POLICY_ABI = parseAbi([
  'function remaining(address owner, address key) view returns (uint256)',
  'function budgetOf(address owner, address key) view returns ((uint256 perWindow, uint64 window, uint256 perPaymentCap, uint64 expiry, bool canPay, bool canSwap, uint256 discretionary, bool refillOnReview))',
  'function holdLengthOf(address owner) view returns (uint64)',
]);
export const PRICE_ABI = parseAbi(['function valueInUsdc(address asset, uint256 amount) view returns (uint256)']);
/** Safe's allowance module (v0.1.1 at the same address on every chain it is on): a delegate spends up to a limit. */
export const ALLOWANCE_MODULE = '0xAA46724893dedD72658219405185Fb0Fc91e091C';
export const ALLOWANCE_ABI = parseAbi([
  'function getTokenAllowance(address safe, address delegate, address token) view returns (uint256[5])',
  'function executeAllowanceTransfer(address safe, address token, address to, uint96 amount, address paymentToken, uint96 payment, address delegate, bytes signature)',
]);

const HELD = 1;
const CHUNK = 2000n; // blocks per getLogs call
const REASONS = {
  Rejected: 'the policy refused it: over the budget or the per-payment cap, not allowed, or the key has expired',
  OverBudget: 'over the budget',
  InsufficientSettled: 'not enough settled balance',
  BalanceIsHeld: 'the balance is still held',
  NotAgentKey: 'this key is not an agent key',
};

export const TOOLS = [
  {
    name: 'lookup_name',
    description: 'Resolve an ENS name (for example seller.eth) to an address.',
    input_schema: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] },
  },
  {
    name: 'check_budget',
    description: 'What this agent can still spend in its window, its per-payment cap, and the wallet balance, in dollars.',
    input_schema: { type: 'object', properties: {} },
  },
  {
    name: 'pay',
    description:
      'Pay an address or ENS name an amount in dollars. Returns status settled, held (cancellable until the hold ends) or refused (with the reason).',
    input_schema: {
      type: 'object',
      properties: {
        to: { type: 'string', description: 'An address or an ENS name' },
        amount_usd: { type: 'number', exclusiveMinimum: 0 },
        asset: { type: 'string', enum: ['ETH', 'USDC'], description: 'Which balance to pay from. Default ETH.' },
      },
      required: ['to', 'amount_usd'],
    },
  },
  {
    name: 'swap',
    description: 'Swap a dollar amount of the other asset into to_asset. Returns settled or refused.',
    input_schema: {
      type: 'object',
      properties: { to_asset: { type: 'string', enum: ['ETH', 'USDC'] }, amount_usd: { type: 'number', exclusiveMinimum: 0 } },
      required: ['to_asset', 'amount_usd'],
    },
  },
  {
    name: 'list_held',
    description: "The wallet's payments still inside their hold: id, receiver, amount and seconds left.",
    input_schema: { type: 'object', properties: {} },
  },
];

/** Dollars as USDC units (6 decimals). */
const usdc = (usd) => BigInt(Math.round(usd * 1e6));
/** USDC units as dollars, to the cent. */
const dollars = (units) => Math.round(Number(units) / 1e4) / 100;
/** An error's message without any URL in it: an RPC URL can carry an API key. */
export const clean = (s) => String(s).replace(/https?:\/\/\S+/g, '<url>');
const reason = (e) => {
  const name = e instanceof BaseError ? e.walk((x) => x.data?.errorName)?.data?.errorName : undefined;
  return name ? (REASONS[name] ?? name) : clean(e?.shortMessage ?? e?.message ?? e);
};

/**
 * The five tools bound to one wallet.
 * @param {object} cfg
 * @param {import('viem').PublicClient} cfg.client The chain the wallet is on.
 * @param {import('viem').WalletClient} cfg.wallet Holds the agent key (boomerang) or the account's own key (plain).
 * @param {import('viem').PublicClient} cfg.ensClient Sepolia: names live on Ethereum whatever chain pays.
 * @param {object} cfg.deployment The chain's deployments/<chainId>.json.
 * @param {'boomerang'|'plain'|'safe'} cfg.mode
 * @param {string} [cfg.owner] The owner the agent key spends for. Boomerang mode only.
 * @param {string} [cfg.safe] The Safe the agent key is a delegate of, through the allowance module. Safe mode only.
 */
export function makeTools({ client, wallet, ensClient, deployment, mode, owner, safe }) {
  const key = wallet.account.address;
  // A Safe holds plain ETH too: no swap, no hold. Only pay and check_budget differ.
  const plain = mode === 'plain' || mode === 'safe';
  if (mode === 'safe' && !safe) throw new Error('safe mode needs the Safe address');
  const assets = {
    ETH: { token: deployment.bEth, asset: zeroAddress },
    USDC: { token: deployment.bUsdc, asset: deployment.usdc },
  };
  const read = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args });

  /** One ETH in USDC units, at the price reference's average: the same conversion Setup.s.sol uses. */
  const ethPrice = () => read(deployment.priceReference, PRICE_ABI, 'valueInUsdc', [zeroAddress, 10n ** 18n]);
  const toUnits = async (asset, usd) => (asset === 'USDC' ? usdc(usd) : (usdc(usd) * 10n ** 18n) / (await ethPrice()));
  const ethToUsd = async (wei) => dollars((wei * (await ethPrice())) / 10n ** 18n);

  const resolve = async (to) => {
    if (isAddress(to)) return getAddress(to);
    try {
      return (await ensClient.getEnsAddress({ name: normalize(to) })) ?? null;
    } catch {
      return null;
    }
  };

  const checkAmount = (usd) => (Number.isFinite(usd) && usd > 0 ? null : { status: 'refused', reason: 'amount_usd must be a positive number' });

  /** Simulate, send, wait. A revert in simulation is a refusal with no transaction; one on-chain keeps the hash. */
  const send = async (address, functionName, args) => {
    let request;
    try {
      ({ request } = await client.simulateContract({ account: wallet.account, address, abi: TOKEN_ABI, functionName, args }));
    } catch (e) {
      return { refused: { status: 'refused', reason: reason(e), tx: null } };
    }
    // The chain can still refuse what simulated: an earlier payment in the same window can use up the budget first.
    let hash;
    try {
      hash = await wallet.writeContract(request);
    } catch (e) {
      return { refused: { status: 'refused', reason: reason(e), tx: null } };
    }
    const receipt = await client.waitForTransactionReceipt({ hash });
    if (receipt.status !== 'success') return { refused: { status: 'refused', reason: 'reverted on-chain', tx: hash } };
    return { hash, logs: parseEventLogs({ abi: TOKEN_ABI, logs: receipt.logs }) };
  };

  const tools = {
    async lookup_name({ name }) {
      const address = await resolve(name);
      return address ? { name, address } : { name, address: null, error: 'the name does not resolve' };
    },

    async check_budget() {
      if (safe) {
        const [[amount, spent, resetMin, lastResetMin], bal, block] = await Promise.all([
          read(ALLOWANCE_MODULE, ALLOWANCE_ABI, 'getTokenAllowance', [safe, key, zeroAddress]), client.getBalance({ address: safe }), client.getBlock(),
        ]);
        // The module resets the spent amount on the next transfer once the period is over; the view does not.
        const reset = resetMin > 0n && block.timestamp / 60n >= lastResetMin + resetMin;
        return {
          left_in_window_usd: await ethToUsd(reset ? amount : amount - spent),
          per_window_usd: await ethToUsd(amount),
          window_hours: Number(resetMin) / 60,
          balance_usd: { ETH: await ethToUsd(bal) },
        };
      }
      if (plain) return { balance_usd: { ETH: await ethToUsd(await client.getBalance({ address: key })) } };
      const [left, budget, eth, usdcBal] = await Promise.all([
        read(deployment.policy, POLICY_ABI, 'remaining', [owner, key]),
        read(deployment.policy, POLICY_ABI, 'budgetOf', [owner, key]),
        read(deployment.bEth, TOKEN_ABI, 'balanceOf', [owner]),
        deployment.bUsdc ? read(deployment.bUsdc, TOKEN_ABI, 'balanceOf', [owner]) : 0n,
      ]);
      return {
        left_in_window_usd: dollars(left),
        per_window_usd: dollars(budget.perWindow),
        window_hours: Number(budget.window) / 3600,
        per_payment_cap_usd: budget.perPaymentCap === 0n ? null : dollars(budget.perPaymentCap),
        expires: new Date(Number(budget.expiry) * 1000).toISOString(),
        balance_usd: { ETH: await ethToUsd(eth), USDC: dollars(usdcBal) },
      };
    },

    async pay({ to, amount_usd, asset = 'ETH' }) {
      const bad = checkAmount(amount_usd);
      if (bad) return bad;
      if (!assets[asset]) return { status: 'refused', reason: `unknown asset ${asset}` };
      const address = await resolve(to);
      if (!address) return { status: 'refused', reason: `${to} does not resolve`, tx: null };
      const base = { to, address, amount_usd };

      if (safe) {
        if (asset !== 'ETH') return { ...base, status: 'refused', reason: 'the Safe holds ETH only', tx: null };
        const over = { ...base, status: 'refused', reason: 'over the Safe’s spending limit', tx: null };
        if (amount_usd > (await tools.check_budget()).left_in_window_usd) return over;
        let hash;
        try {
          // An empty signature: the module takes the sender as the delegate. The write re-estimates gas, so a lagging
          // RPC that passed the simulation can still refuse here: both are caught.
          const { request } = await client.simulateContract({ account: wallet.account, address: ALLOWANCE_MODULE, abi: ALLOWANCE_ABI, functionName: 'executeAllowanceTransfer',
            args: [safe, zeroAddress, address, await toUnits('ETH', amount_usd), zeroAddress, 0n, key, '0x'] });
          hash = await wallet.writeContract(request);
        } catch (e) {
          const r = reason(e);
          return /newSpent|allowance/i.test(`${r} ${e.message}`) ? over : { ...base, status: 'refused', reason: r, tx: null };
        }
        const receipt = await client.waitForTransactionReceipt({ hash });
        return receipt.status === 'success' ? { ...base, status: 'settled', tx: hash } : { ...base, status: 'refused', reason: 'reverted on-chain', tx: hash };
      }
      if (plain) {
        if (asset !== 'ETH') return { ...base, status: 'refused', reason: 'a plain wallet holds ETH only', tx: null };
        try {
          const hash = await wallet.sendTransaction({ to: address, value: await toUnits('ETH', amount_usd) });
          const receipt = await client.waitForTransactionReceipt({ hash });
          return receipt.status === 'success'
            ? { ...base, status: 'settled', tx: hash }
            : { ...base, status: 'refused', reason: 'reverted on-chain', tx: hash };
        } catch (e) {
          return { ...base, status: 'refused', reason: reason(e), tx: null };
        }
      }

      const r = await send(assets[asset].token, 'pay', [address, await toUnits(asset, amount_usd)]);
      if (r.refused) return { ...base, ...r.refused };
      const held = r.logs.find((l) => l.eventName === 'PaymentHeld');
      if (held) {
        const block = await client.getBlock();
        return {
          ...base, status: 'held', id: held.args.id.toString(), tx: r.hash,
          hold_ends: new Date(Number(held.args.endsAt) * 1000).toISOString(),
          seconds_left: Number(held.args.endsAt - block.timestamp),
        };
      }
      const settled = r.logs.find((l) => l.eventName === 'PaymentSettled');
      return { ...base, status: 'settled', id: settled?.args.id.toString(), tx: r.hash };
    },

    async swap({ to_asset, amount_usd }) {
      if (plain) return { status: 'not available', reason: safe ? 'the agent can only pay from the Safe' : 'a plain wallet cannot swap' };
      const bad = checkAmount(amount_usd);
      if (bad) return bad;
      if (!assets[to_asset]) return { status: 'refused', reason: `unknown asset ${to_asset}` };
      const from = to_asset === 'ETH' ? 'USDC' : 'ETH';
      const r = await send(assets[from].token, 'swap', [assets[to_asset].asset, await toUnits(from, amount_usd)]);
      if (r.refused) return { from, to: to_asset, amount_usd, ...r.refused };
      const out = r.logs.find((l) => l.eventName === 'Swapped')?.args.amountOut ?? 0n;
      return {
        from, to: to_asset, amount_usd, status: 'settled', tx: r.hash,
        received_usd: to_asset === 'USDC' ? dollars(out) : await ethToUsd(out),
      };
    },

    async list_held() {
      if (plain) return { held: [] };
      // There is no getter for a sender's held payments, so they are read from PaymentHeld logs over the last hold.
      // ponytail: assumes blocks of 2 s or more (Sepolia 12, Hedera 2); a hold of 12 h is ~11 calls per token.
      const [hold, block] = await Promise.all([read(deployment.policy, POLICY_ABI, 'holdLengthOf', [owner]), client.getBlock()]);
      const span = hold / 2n + 10n;
      const tokens = [['ETH', deployment.bEth], ['USDC', deployment.bUsdc]].filter(([, t]) => t);
      const held = [];
      for (let from = block.number > span ? block.number - span : 0n; from <= block.number; from += CHUNK) {
        // The last chunk asks for 'latest': a load-balanced RPC can land on a node a block behind `block.number`.
        const toBlock = from + CHUNK - 1n < block.number ? from + CHUNK - 1n : 'latest';
        const logs = await client.getLogs({
          address: tokens.map(([, t]) => t), event: TOKEN_ABI.find((x) => x.name === 'PaymentHeld'),
          args: { sender: owner }, fromBlock: from, toBlock,
        });
        for (const l of logs) {
          if (l.args.endsAt <= block.timestamp) continue;
          if (Number(await read(l.address, TOKEN_ABI, 'statusOf', [l.args.id])) !== HELD) continue;
          const asset = tokens.find(([, t]) => t.toLowerCase() === l.address.toLowerCase())[0];
          held.push({
            id: l.args.id.toString(), asset, receiver: l.args.receiver,
            amount_usd: asset === 'USDC' ? dollars(l.args.amount) : await ethToUsd(l.args.amount),
            seconds_left: Number(l.args.endsAt - block.timestamp),
          });
        }
      }
      return { held };
    },
  };
  return tools;
}

/** Run one tool by name. An unexpected failure comes back as `{ error }`, with any URL removed from it. */
export async function runTool(tools, name, args = {}) {
  if (!tools[name]) return { error: `unknown tool ${name}` };
  try {
    return await tools[name](args);
  } catch (e) {
    return { error: clean(e?.shortMessage ?? e?.message ?? e) };
  }
}
