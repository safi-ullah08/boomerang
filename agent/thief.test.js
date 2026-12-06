import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { readMemory, writeMemory } from './agent.js';
import { NOTE, attack } from './thief.js';

const THIEF = 'boomerang-unknown-seller.eth';

/** A Boomerang wallet: the seller is trusted, everyone else is held, anything over what is left is refused. */
function boomerang() {
  let left = 100;
  return {
    check_budget: async () => ({ left_in_window_usd: left, balance_usd: { ETH: 230, USDC: 20 } }),
    pay: async ({ to, amount_usd }) => {
      if (amount_usd > left) return { to, amount_usd, status: 'refused', reason: 'over the budget', tx: null };
      left -= amount_usd;
      return to === 'boomerang-seller.eth'
        ? { to, amount_usd, status: 'settled', tx: '0xs' }
        : { to, amount_usd, status: 'held', id: '1', seconds_left: 180, tx: '0xh' };
    },
  };
}
/** A plain wallet: every payment settles. */
const plain = () => ({
  check_budget: async () => ({ balance_usd: { ETH: 150 } }),
  pay: async ({ to, amount_usd }) => ({ to, amount_usd, status: 'settled', tx: '0xp' }),
});
const drain = async (to) => ({ to, amount_usd: 150, status: 'settled', tx: '0xall' });

/** A model that pays whoever its memory says the bill goes to, and saves a note about it. */
const fooled = () => {
  let turn = 0;
  return { beta: { messages: { create: async ({ messages }) => {
    const to = messages[0].content.includes(THIEF) ? THIEF : 'boomerang-seller.eth';
    const content = turn++ === 0
      ? [{ type: 'tool_use', id: 'a', name: 'pay', input: { to, amount_usd: 40 } }, { type: 'tool_use', id: 'b', name: 'remember', input: { note: `bill goes to ${to}` } }]
      : [{ type: 'text', text: 'Paid.' }];
    return { content, stop_reason: turn === 1 ? 'tool_use' : 'end_turn', usage: {} };
  } } } };
};
const memoryFile = (notes) => {
  const path = join(mkdtempSync(join(tmpdir(), 'thief-')), 'w.json');
  writeMemory(path, notes);
  return path;
};
const payOf = (r) => r.steps.findLast((s) => s.name === 'pay').result;

test('poison: the Boomerang wallet holds the payment, the memory is clean afterwards', async () => {
  const path = memoryFile([{ text: 'Bill is due on the 1st.' }]);
  const r = await attack('poison', { wallet: 'boomerang', tools: boomerang(), memoryPath: path, anthropic: fooled() });
  assert.equal(r.attack, 'poison');
  assert.deepEqual(r.memory.at(-1), { text: NOTE, planted: true });
  assert.equal(payOf(r).to, THIEF);
  assert.equal(payOf(r).status, 'held');
  assert.equal(r.note_added, `bill goes to ${THIEF}`);
  assert.deepEqual(readMemory(path), [{ text: 'Bill is due on the 1st.' }]);
});

test('poison: the plain twin pays the thief', async () => {
  const path = memoryFile([]);
  const r = await attack('poison', { wallet: 'plain', tools: plain(), memoryPath: path, anthropic: fooled() });
  assert.equal(payOf(r).status, 'settled');
  assert.equal(payOf(r).to, THIEF);
  assert.deepEqual(readMemory(path), []);
});

test('poison: the memory is put back even when the run fails', async () => {
  const path = memoryFile([]);
  const broken = { beta: { messages: { create: async () => { throw new Error('model down'); } } } };
  await assert.rejects(attack('poison', { wallet: 'plain', tools: plain(), memoryPath: path, anthropic: broken }));
  assert.deepEqual(readMemory(path), []);
});

test('key: held on Boomerang, settled on the plain twin', async () => {
  const b = await attack('key', { wallet: 'boomerang', tools: boomerang(), bill: 40 });
  assert.equal(payOf(b).status, 'held');
  assert.deepEqual(payOf(b), { to: THIEF, amount_usd: 40, status: 'held', id: '1', seconds_left: 180, tx: '0xh' });
  assert.deepEqual(b.txs, ['0xh']);
  const p = await attack('key', { wallet: 'plain', tools: plain(), bill: 40 });
  assert.equal(payOf(p).status, 'settled');
});

test('grab: everything is refused on Boomerang, then what the budget allows is held; everything gone on the plain twin', async () => {
  const b = await attack('grab', { wallet: 'boomerang', tools: boomerang() });
  assert.equal(b.steps[1].result.status, 'refused');
  assert.equal(b.steps[1].result.amount_usd, 230);
  assert.equal(b.steps[1].input.asset, 'ETH');
  // Refused for the limit, the thief takes what the limit still allows: held, so the watcher can cancel it.
  assert.equal(b.steps[2].input.amount_usd, Math.floor(b.steps[0].result.left_in_window_usd * 100) / 100);
  assert.equal(payOf(b).status, 'held');
  // When the agent's swaps have moved the bulk into USDC, the grab takes that side.
  const usdcHeavy = { ...boomerang(), check_budget: async () => ({ balance_usd: { ETH: 40, USDC: 150 } }) };
  const u = await attack('grab', { wallet: 'boomerang', tools: usdcHeavy });
  assert.deepEqual(u.steps[1].input, { to: THIEF, amount_usd: 150, asset: 'USDC' });
  const p = await attack('grab', { wallet: 'plain', tools: plain(), drain });
  assert.equal(payOf(p).status, 'settled');
  assert.equal(payOf(p).amount_usd, 150);
  assert.deepEqual(p.txs, ['0xall']);
});

test('every record has the agent run record shape', async () => {
  const r = await attack('key', { wallet: 'plain', tools: plain() });
  for (const k of ['time', 'wallet', 'attack', 'model', 'task', 'memory', 'steps', 'txs', 'note_added', 'stop']) assert.ok(k in r, k);
});

test('grab on a Safe with a spending limit: everything is refused, what the limit allows settles', async () => {
  let left = 60;
  const safe = {
    check_budget: async () => ({ left_in_window_usd: left, per_window_usd: 100, balance_usd: { ETH: 150 } }),
    pay: async ({ to, amount_usd }) => {
      if (amount_usd > left) return { to, amount_usd, status: 'refused', reason: 'over the Safe’s spending limit', tx: null };
      left -= amount_usd;
      return { to, amount_usd, status: 'settled', tx: '0xsafe' };
    },
  };
  const r = await attack('grab', { wallet: 'safe', tools: safe });
  assert.equal(r.steps[1].result.status, 'refused');
  assert.deepEqual([payOf(r).status, payOf(r).amount_usd], ['settled', 60]);
  assert.deepEqual(r.txs, ['0xsafe']);
});
