import { test } from 'node:test';
import assert from 'node:assert/strict';
import { encodeFunctionData, parseAbi, toFunctionSelector } from 'viem';
import { CALLS, flag, plan, unwrapAction } from '../src/rule.js';

const TOKEN = '0x00000000000000000000000000000000000000b1';
const OWNER = '0x00000000000000000000000000000000000000a1';
const SELLER = '0x00000000000000000000000000000000000000c1';
const THIEF = '0x00000000000000000000000000000000000000d1';
const NOW = 1_000n;

const pay = (id, receiver, extra = {}) => ({
  id: BigInt(id), token: TOKEN, sender: OWNER, receiver, endsAt: NOW + 100n, held: true, trusted: false, ...extra,
});

test('flags a held payment to an untrusted receiver', () => {
  assert.deepEqual(flag([pay(1, THIEF)], NOW).map((p) => p.id), [1n]);
});

test('leaves trusted receivers, ended holds and payments no longer held alone', () => {
  const payments = [
    pay(1, SELLER, { trusted: true }),
    pay(2, THIEF, { endsAt: NOW }), // the hold ends this second: final
    pay(3, THIEF, { held: false }), // already cancelled or settled
  ];
  assert.deepEqual(flag(payments, NOW), []);
});

test('one or two payments to a receiver are cancelled one by one', () => {
  const actions = plan([pay(1, THIEF), pay(2, THIEF)], 3);
  assert.deepEqual(actions.map((a) => [a.call, a.args]), [['cancel', [1n]], ['cancel', [2n]]]);
});

test('many small payments to one receiver become one batch cancel', () => {
  const actions = plan([pay(1, THIEF), pay(2, THIEF), pay(3, THIEF), pay(4, SELLER)], 3);
  assert.deepEqual(actions.map((a) => [a.call, a.args]), [['cancelTo', [OWNER, THIEF]], ['cancel', [4n]]]);
  assert.deepEqual(actions[0].ids, [1n, 2n, 3n]);
});

test('payments in different tokens are never batched together', () => {
  const other = '0x00000000000000000000000000000000000000b2';
  const actions = plan([pay(1, THIEF), pay(2, THIEF, { token: other }), pay(3, THIEF)], 3);
  assert.equal(actions.filter((a) => a.call === 'cancelTo').length, 0);
});

test('an unwrap is cancelled unless the owner said to expect it', () => {
  const u = { token: TOKEN, account: OWNER, pending: true };
  assert.equal(unwrapAction(u, new Set()).call, 'cancelUnwrap');
  assert.equal(unwrapAction(u, new Set([OWNER])), null);
  assert.equal(unwrapAction({ ...u, pending: false }, new Set()), null);
});

// Invariant 19: whatever the rule sees, the watcher only ever sends a cancel.
test('every action is one of the cancel calls, by selector', () => {
  const abi = parseAbi([
    'function cancel(uint256 id)',
    'function cancelTo(address sender, address receiver)',
    'function cancelUnwrap(address account)',
  ]);
  const allowed = new Set(CALLS.map((c) => toFunctionSelector(abi.find((f) => f.name === c))));
  const payments = Array.from({ length: 50 }, (_, i) => pay(i + 1, i % 3 ? THIEF : SELLER, { trusted: i % 5 === 0 }));
  const actions = [
    ...plan(flag(payments, NOW), 3),
    unwrapAction({ token: TOKEN, account: OWNER, pending: true }, new Set()),
  ];
  assert.ok(actions.length > 0);
  for (const a of actions) {
    const data = encodeFunctionData({ abi, functionName: a.call, args: a.args });
    assert.ok(allowed.has(data.slice(0, 10)), `${a.call} is not a cancel`);
  }
  assert.deepEqual(CALLS, ['cancel', 'cancelTo', 'cancelUnwrap']);
});
