import { test } from 'node:test';
import assert from 'node:assert/strict';
import { decide, features, floor, profile, score, warmup } from '../src/guardian.js';

const SHOPS = ['0x00000000000000000000000000000000000000c1', '0x00000000000000000000000000000000000000c2'];
const THIEF = '0x00000000000000000000000000000000000000d1';
const NOW = 1_800_000_000;
const NOON = Math.floor(NOW / 86400) * 86400 + 12 * 3600;
const LIMITS = { maxAmount: 100, maxToNewReceiverPerHour: 3 };
const prof = profile(warmup(SHOPS, NOW, 3));
const f = (receiver, amount, recent = [], time = NOON) => features({ receiver, amount, time }, prof, recent);

test('the warm-up history gives a usual amount of a few tokens to known shops in working hours', () => {
  assert.equal(prof.n, 30);
  assert.ok(prof.median >= 2 && prof.median <= 4);
  assert.ok(prof.receivers.has(SHOPS[0]));
});

test('a usual payment to a known shop scores zero and is allowed', () => {
  const x = f(SHOPS[1], prof.median);
  assert.equal(score(x).score, 0);
  assert.equal(decide(x, LIMITS, 0.5, null).action, 'allow');
});

test('a small first payment to a new shop is allowed: new alone is normal', () => {
  const d = decide(f(THIEF, 3), LIMITS, 0.5, null);
  assert.equal(d.action, 'allow');
  assert.match(d.reason, /never paid before/);
});

test('a large payment to a new receiver at 3am is cancelled by the score', () => {
  const night = NOON - 9 * 3600;
  const d = decide(f(THIEF, 60, [], night), LIMITS, 0.5, null);
  assert.deepEqual([d.action, d.by], ['cancel', 'score']);
  assert.match(d.reason, /x the usual/);
});

test('the floor cancels over the cap and bursts to a new receiver, whatever the model says', () => {
  const allow = { cancel: false, reason: 'looks fine' };
  assert.deepEqual(decide(f(SHOPS[0], 101), LIMITS, 0.5, allow).by, 'floor');
  const burst = [1, 2, 3].map(() => ({ receiver: THIEF, amount: 3, time: NOON - 60 }));
  const d = decide(f(THIEF, 3, burst), LIMITS, 0.5, allow);
  assert.deepEqual([d.action, d.by], ['cancel', 'floor']);
  assert.equal(floor(f(SHOPS[0], 3, burst), LIMITS), null, 'a known receiver is not a burst to a new one');
});

test('below the floor the model decides, both ways', () => {
  const big = f(THIEF, 60);
  assert.equal(decide(big, LIMITS, 0.5, { cancel: false, reason: 'r' }).action, 'allow');
  assert.equal(decide(f(SHOPS[0], 3), LIMITS, 0.5, { cancel: true, reason: 'r' }).action, 'cancel');
});

test('features hold numbers and booleans only: no address or text reaches the model', () => {
  for (const v of Object.values(f(THIEF, 60))) assert.ok(['number', 'boolean'].includes(typeof v) || v === null);
});
