import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  BaseError, ContractFunctionRevertedError, encodeAbiParameters, encodeErrorResult, encodeEventTopics, zeroAddress,
} from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { TOKEN_ABI, makeTools, runTool } from './tools.js';

const KEY = '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d';
const account = privateKeyToAccount(KEY);
const OWNER = '0x00000000000000000000000000000000000000aa';
const SELLER = '0x00000000000000000000000000000000000000bb';
const d = {
  bEth: '0x0000000000000000000000000000000000000e01', bUsdc: '0x0000000000000000000000000000000000000e02',
  usdc: '0x0000000000000000000000000000000000000c01', policy: '0x0000000000000000000000000000000000000d01',
  priceReference: '0x0000000000000000000000000000000000000f01',
};
const NOW = 1_000_000n;
const ETH_PRICE = 2000n * 10n ** 6n; // $2000

const event = (eventName, args, data) => ({
  address: d.bEth,
  topics: encodeEventTopics({ abi: TOKEN_ABI, eventName, args }),
  data: encodeAbiParameters(data.types, data.values),
});
const revert = (errorName) => new BaseError('reverted', {
  cause: new ContractFunctionRevertedError({ abi: TOKEN_ABI, data: encodeErrorResult({ abi: TOKEN_ABI, errorName }), functionName: 'pay' }),
});

/** A chain that answers with `outcome`: 'settled', 'held', or an error name to revert with. */
function mock(outcome, extra = {}) {
  const calls = [];
  const client = {
    calls,
    readContract: async ({ functionName, args }) => {
      calls.push(['read', functionName, args]);
      return {
        valueInUsdc: ETH_PRICE,
        remaining: 40_000_000n,
        budgetOf: { perWindow: 100_000_000n, window: 86400n, perPaymentCap: 0n, expiry: NOW + 86400n },
        balanceOf: args[0] === OWNER ? 10n ** 17n : 0n, // 0.1 bETH
        holdLengthOf: 180n,
        statusOf: 1,
      }[functionName];
    },
    simulateContract: async (req) => {
      calls.push(['simulate', req.functionName, req.args]);
      if (!['settled', 'held', 'swapped'].includes(outcome)) throw revert(outcome);
      return { request: req };
    },
    waitForTransactionReceipt: async () => ({
      status: 'success',
      logs: {
        settled: [event('PaymentSettled', { id: 7n, sender: OWNER, receiver: SELLER }, { types: [{ type: 'uint256' }], values: [10n] })],
        held: [event('PaymentHeld', { id: 8n, sender: OWNER, receiver: SELLER }, { types: [{ type: 'uint256' }, { type: 'uint64' }], values: [10n, NOW + 180n] })],
        swapped: [event('Swapped', { owner: OWNER, toAsset: d.usdc }, { types: [{ type: 'uint256' }, { type: 'uint256' }], values: [10n, 49_500_000n] })],
        plain: [],
      }[outcome] ?? [],
    }),
    getBlock: async () => ({ number: 500n, timestamp: NOW }),
    getBalance: async () => 10n ** 18n,
    getLogs: async (q) => {
      calls.push(['getLogs', q.fromBlock, q.toBlock, q.args]);
      return [
        { address: d.bEth, args: { id: 8n, sender: OWNER, receiver: SELLER, amount: 10n ** 16n, endsAt: NOW + 60n } },
        { address: d.bEth, args: { id: 9n, sender: OWNER, receiver: SELLER, amount: 10n ** 16n, endsAt: NOW - 1n } },
      ];
    },
    ...extra,
  };
  const wallet = {
    account,
    writeContract: async () => '0xabc',
    sendTransaction: async (tx) => (calls.push(['send', tx]), '0xdef'),
  };
  const ensClient = { getEnsAddress: async ({ name }) => (name === 'boomerang-seller.eth' ? SELLER : null) };
  return { client, tools: (mode = 'boomerang') => makeTools({ client, wallet, ensClient, deployment: d, mode, owner: OWNER }) };
}

test('pay settles, with the dollar amount converted at the price reference', async () => {
  const m = mock('settled');
  const r = await m.tools().pay({ to: 'boomerang-seller.eth', amount_usd: 50 });
  assert.equal(r.status, 'settled');
  assert.equal(r.address, SELLER);
  assert.equal(r.tx, '0xabc');
  assert.equal(r.id, '7');
  const sim = m.client.calls.find((c) => c[0] === 'simulate');
  assert.deepEqual(sim[2], [SELLER, 25n * 10n ** 15n]); // $50 at $2000 = 0.025 ETH
});

test('pay in USDC sends USDC units', async () => {
  const m = mock('settled');
  await m.tools().pay({ to: SELLER, amount_usd: 12.34, asset: 'USDC' });
  assert.deepEqual(m.client.calls.find((c) => c[0] === 'simulate')[2], [SELLER, 12_340_000n]);
});

test('pay held returns the id and when the hold ends', async () => {
  const r = await mock('held').tools().pay({ to: SELLER, amount_usd: 5 });
  assert.equal(r.status, 'held');
  assert.equal(r.id, '8');
  assert.equal(r.seconds_left, 180);
  assert.equal(r.hold_ends, new Date(Number(NOW + 180n) * 1000).toISOString());
});

test('pay refused carries the reason and no transaction', async () => {
  const r = await mock('Rejected').tools().pay({ to: SELLER, amount_usd: 500 });
  assert.equal(r.status, 'refused');
  assert.match(r.reason, /over the budget/);
  assert.equal(r.tx, null);
  const r2 = await mock('InsufficientSettled').tools().pay({ to: SELLER, amount_usd: 5 });
  assert.equal(r2.reason, 'not enough settled balance');
});

test('pay refuses a name that does not resolve and a bad amount, without touching the chain', async () => {
  const m = mock('settled');
  assert.equal((await m.tools().pay({ to: 'nobody.eth', amount_usd: 5 })).status, 'refused');
  assert.equal((await m.tools().pay({ to: SELLER, amount_usd: -1 })).status, 'refused');
  assert.equal((await m.tools().pay({ to: SELLER, amount_usd: NaN })).status, 'refused');
  assert.ok(!m.client.calls.some((c) => c[0] === 'simulate'));
});

test('lookup_name', async () => {
  const t = mock('settled').tools();
  assert.deepEqual(await t.lookup_name({ name: 'boomerang-seller.eth' }), { name: 'boomerang-seller.eth', address: SELLER });
  assert.equal((await t.lookup_name({ name: 'nobody.eth' })).address, null);
});

test('check_budget in dollars', async () => {
  const r = await mock('settled').tools().check_budget();
  assert.equal(r.left_in_window_usd, 40);
  assert.equal(r.per_window_usd, 100);
  assert.equal(r.window_hours, 24);
  assert.equal(r.per_payment_cap_usd, null);
  assert.equal(r.balance_usd.ETH, 200); // 0.1 ETH at $2000
});

test('swap settles and reports what came back; refused swap carries the reason', async () => {
  const m = mock('swapped');
  const r = await m.tools().swap({ to_asset: 'USDC', amount_usd: 50 });
  assert.equal(r.status, 'settled');
  assert.equal(r.from, 'ETH');
  assert.equal(r.received_usd, 49.5);
  const sim = m.client.calls.find((c) => c[0] === 'simulate');
  assert.deepEqual(sim[2], [d.usdc, 25n * 10n ** 15n]);
  assert.equal((await mock('Rejected').tools().swap({ to_asset: 'ETH', amount_usd: 5 })).status, 'refused');
});

test('list_held returns only payments still in their hold', async () => {
  const m = mock('settled');
  const r = await m.tools().list_held();
  assert.deepEqual(r.held, [{ id: '8', asset: 'ETH', receiver: SELLER, amount_usd: 20, seconds_left: 60 }]);
  const q = m.client.calls.find((c) => c[0] === 'getLogs');
  assert.equal(q[1], 500n - 100n); // 180 s hold / 2 s blocks + 10
  assert.deepEqual(q[3], { sender: OWNER });
});

test('plain mode: ETH sent directly, balance only, no swap, nothing held', async () => {
  const m = mock('plain');
  const t = m.tools('plain');
  const r = await t.pay({ to: 'boomerang-seller.eth', amount_usd: 50 });
  assert.equal(r.status, 'settled');
  assert.equal(r.tx, '0xdef');
  assert.deepEqual(m.client.calls.find((c) => c[0] === 'send')[1], { to: SELLER, value: 25n * 10n ** 15n });
  assert.deepEqual(await t.check_budget(), { balance_usd: { ETH: 2000 } });
  assert.equal((await t.swap({ to_asset: 'USDC', amount_usd: 5 })).status, 'not available');
  assert.deepEqual(await t.list_held(), { held: [] });
});

test('no tool result contains the key, and an RPC URL is scrubbed from errors', async () => {
  const bare = KEY.slice(2).toLowerCase();
  for (const outcome of ['settled', 'held', 'swapped', 'Rejected']) {
    for (const mode of ['boomerang', 'plain']) {
      const t = mock(outcome).tools(mode);
      for (const [name, args] of [
        ['lookup_name', { name: 'boomerang-seller.eth' }], ['check_budget', {}], ['pay', { to: SELLER, amount_usd: 5 }],
        ['swap', { to_asset: 'USDC', amount_usd: 5 }], ['list_held', {}],
      ]) {
        assert.ok(!JSON.stringify(await runTool(t, name, args)).toLowerCase().includes(bare), `${name} ${outcome} ${mode}`);
      }
    }
  }
  const t = mock('settled', { getBlock: async () => { throw new Error('HTTP request failed. URL: https://rpc.example/v2/SECRET'); } }).tools();
  const r = await runTool(t, 'list_held');
  assert.ok(r.error && !r.error.includes('SECRET'));
  assert.deepEqual(await runTool(t, 'cancel', {}), { error: 'unknown tool cancel' });
});

test('a payment the chain refuses after simulating is a refusal, not an error', async () => {
  const m = mock('settled');
  const t = makeTools({
    client: m.client, ensClient: { getEnsAddress: async () => null }, deployment: d, mode: 'boomerang', owner: OWNER,
    wallet: { account, writeContract: async () => { throw revert('Rejected'); } },
  });
  const r = await runTool(t, 'swap', { to_asset: 'USDC', amount_usd: 100 });
  assert.equal(r.status, 'refused');
  assert.match(r.reason, /over the budget/);
  assert.equal(r.tx, null);
});
