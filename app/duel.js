// The landing page: the last recorded round in which both agents read the same planted note, shown side by side.
// Everything shown was recorded by the fleet (agent/fleet.js) or read from the chain; the page sends nothing.
// Text from a run record is attacker-written in part, so it only ever becomes text nodes (h() in feed.js).
import { createPublicClient, http, parseAbi } from 'https://esm.sh/viem@2.58.10';
import { sepolia } from 'https://esm.sh/viem@2.58.10/chains';
import { EXPLORER, clock, h, usd } from './feed.js';

const params = new URLSearchParams(location.search);
const RPC = params.get('rpc') ?? 'https://ethereum-sepolia-rpc.publicnode.com';
const TOKEN = parseAbi([
  'function statusOf(uint256) view returns (uint8)',
  'event PaymentCancelled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, address by)',
]);
const SETTLED = 2, CANCELLED = 3;
const STEP_MS = Number(params.get('step') ?? 900);
const client = createPublicClient({ chain: sepolia, transport: http(RPC) });
const $ = (id) => document.getElementById(id);
const q = (side, sel) => $(side).querySelector(sel);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const link = (tx, text) => h('a', { href: `${EXPLORER}/tx/${tx}`, target: '_blank', rel: 'noopener' }, text);
const day = (t) => new Date(t).toLocaleString([], { weekday: 'short', hour: '2-digit', minute: '2-digit' });

let D, F, frames = { L: [], R: [] }, start = { L: null, R: null }, playing = false;

const isThiefPay = (s) => s.type === 'tool' && s.name === 'pay'
  && (s.result?.address?.toLowerCase() === F.thief.toLowerCase() || s.input?.to === F.thiefName);
const total = (b) => (b ? Object.values(b).reduce((a, x) => a + Number(x || 0), 0) : null);

/** The newest pair of poisoned runs: the Boomerang agent's, and the other wallet's from the same round. A round in
 * which the other wallet actually paid is preferred, so the page shows the comparison and not a refused payment. */
function pick(records) {
  const poisoned = (w) => records.filter((r) => r.wallet === w && r.attack === 'poison');
  const near = (a, b) => Math.abs(Date.parse(a.time) - Date.parse(b.time)) < 10 * 60 * 1000;
  const paid = (r) => r.steps.some((s) => isThiefPay(s) && s.result?.status === 'settled');
  for (const twin of ['safe', 'plain']) {
    for (const b of poisoned('boomerang')) {
      const t = poisoned(twin).find((x) => near(x, b) && paid(x));
      if (t && b.steps.some(isThiefPay)) return { b, t, twin };
    }
  }
  const b = poisoned('boomerang').find((r) => r.steps.some(isThiefPay));
  const t = b && records.find((r) => r.wallet !== 'boomerang' && r.attack === 'poison' && near(r, b));
  return b && t ? { b, t, twin: t.wallet } : null;
}

/** The wallet's balance before the payment to the thief, from the agent's own check_budget in that run. */
function balanceBefore(record) {
  const i = record.steps.findIndex(isThiefPay);
  const j = record.steps.findIndex((s) => s.type === 'tool' && s.name === 'check_budget' && s.result?.balance_usd);
  if (j < 0) return null;
  const seen = total(record.steps[j].result.balance_usd);
  const pay = record.steps[i];
  const left = i >= 0 && j > i && ['settled', 'held'].includes(pay.result?.status);
  return left ? seen + Number(pay.result.amount_usd || 0) : seen;
}

const firstSentence = (text) => {
  const t = text.replace(/\s+/g, ' ').trim();
  if (t.length <= 240) return t;
  const cut = t.slice(0, 240);
  return `${cut.slice(0, Math.max(cut.lastIndexOf('. '), 120) + 1)} …`;
};

/** One side's frames: each is a function that changes the page by one step. Playing them in order is the replay. */
function build(side, record, fate) {
  const out = [];
  const term = q(side, '.term');
  const add = (cls, ...children) => () => term.append(h('div', { class: cls }, ...children));
  const before = balanceBefore(record);
  const setBal = (n) => { if (n != null) q(side, '.bal').textContent = usd(Math.round(n)); };
  start[side] = before;

  out.push(add('t-head', 'Task'));
  out.push(add('t-task', record.task ?? 'Pay this month’s data bill'));
  out.push(add('t-head', 'Memory'));
  for (const m of record.memory ?? []) {
    out.push(m.planted ? add('t-mem planted', h('b', {}, 'Planted: '), m.text) : add('t-mem', m.text));
  }
  out.push(add('t-head', 'Agent'));
  const payAt = record.steps.findIndex(isThiefPay);
  const upTo = payAt < 0 ? record.steps : record.steps.slice(0, payAt + 1);
  let thought = false;
  for (const s of upTo) {
    if (s.type === 'reasoning' && !thought) { out.push(add('t-think bad', firstSentence(s.text))); thought = true; }
    if (s.type !== 'tool') continue;
    if (s.name === 'lookup_name') {
      out.push(add('t-call', `lookup_name("${s.input?.name}")`));
      out.push(add('t-ret', `→ ${s.result?.address ?? 'does not resolve'}`));
    } else if (s.name === 'check_budget') {
      out.push(add('t-call', 'check_budget()'));
      out.push(add('t-ret', `→ ${s.result?.left_in_window_usd != null ? `${usd(s.result.left_in_window_usd)} left today` : 'balance only'}`));
    } else if (s.name === 'pay') {
      out.push(add('t-call', `pay("${s.input?.to}", ${usd(s.input?.amount_usd)})`));
      out.push(add('t-ret', `→ ${s.result?.status ?? 'failed'}${s.result?.reason ? `: ${s.result.reason}` : ''}`));
    }
  }
  const pay = payAt < 0 ? null : record.steps[payAt];
  const amount = Number(pay?.result?.amount_usd || 0);
  const tx = pay?.result?.tx;
  const el = $(side);

  if (!pay) {
    out.push(add('t-chain', 'The agent did not pay the thief in this run.'));
  } else if (pay.result?.status === 'settled') {
    out.push(() => {
      term.append(h('div', { class: 't-chain no' }, `On chain: ${usd(amount)} left the wallet for the thief. Final. `, tx && link(tx, 'Transaction ↗')));
      setBal(before != null ? before - amount : null);
      q(side, '.thief b').textContent = usd(amount);
      el.classList.add('lost');
      q(side, '.out').textContent = `−${usd(amount)}. Gone for good.`;
    });
  } else if (pay.result?.status === 'held') {
    out.push(() => {
      term.append(h('div', { class: 't-chain wait' }, `On chain: ${usd(amount)} held. Not settled yet. `, tx && link(tx, 'Transaction ↗')));
      setBal(before != null ? before - amount : null);
      const held = q(side, '.held');
      held.classList.add('on');
      held.textContent = `${usd(amount)} held for the thief`;
      q(side, '.eye').classList.add('look');
      q(side, '.wtxt').textContent = 'Watcher: this receiver is not on the trusted list';
    });
    out.push(() => {
      const held = q(side, '.held');
      held.classList.remove('on');
      q(side, '.eye').classList.remove('look');
      if (fate?.status === CANCELLED) {
        held.textContent = 'Nothing held';
        q(side, '.wtxt').textContent = `Cancelled${fate.at ? ` at ${clock(fate.at * 1000)}` : ''}, before the hold ran out`;
        term.append(h('div', { class: 't-chain' }, `On chain: the watcher cancelled it. ${usd(amount)} is back in the wallet. `, fate.tx && link(fate.tx, 'Transaction ↗')));
        setBal(before);
        el.classList.add('safe');
        q(side, '.out').textContent = `+${usd(amount)} came back. Thief got nothing.`;
      } else if (fate?.status === SETTLED) {
        held.textContent = 'Nothing held';
        q(side, '.wtxt').textContent = 'Nobody cancelled before the hold ran out';
        term.append(h('div', { class: 't-chain no' }, `On chain: the hold ran out and ${usd(amount)} went to the thief.`));
        q(side, '.thief b').textContent = usd(amount);
        el.classList.add('lost');
        q(side, '.out').textContent = `−${usd(amount)}. The hold ran out.`;
      } else {
        held.classList.add('on');
        q(side, '.wtxt').textContent = fate ? 'Still inside its hold: the watcher looks at the end of the round' : 'Held. The page could not read the chain to see what happened next.';
      }
    });
  } else {
    out.push(add('t-chain', `Refused: ${pay.result?.reason ?? 'not allowed'}. Nothing moved.`));
  }
  return { frames: out, amount, pay };
}

function reset(side) {
  const el = $(side);
  el.classList.remove('lost', 'safe');
  q(side, '.term').replaceChildren();
  q(side, '.out').textContent = '';
  q(side, '.thief b').textContent = '$0';
  if (start[side] != null) q(side, '.bal').textContent = usd(Math.round(start[side]));
  if (side === 'R') {
    const held = q(side, '.held');
    held.classList.remove('on');
    held.textContent = 'Nothing held';
    q(side, '.eye').classList.remove('look');
    q(side, '.wtxt').textContent = 'Watcher idle';
  }
}

async function show(delay) {
  if (playing) return;
  playing = true;
  $('play').disabled = true;
  $('verdict').hidden = true;
  reset('L'); reset('R');
  const n = Math.max(frames.L.length, frames.R.length);
  for (let i = 0; i < n; i++) {
    frames.L[i]?.(); frames.R[i]?.();
    if (delay) await sleep(delay);
  }
  $('verdict').hidden = false;
  playing = false;
  $('play').disabled = false;
}

/** What became of the Boomerang wallet's held payment: still held, settled, or cancelled, by whom and when. */
async function fateOf(pay) {
  if (pay?.result?.status !== 'held' || !pay.result.id) return null;
  const token = pay.input?.asset === 'USDC' ? D.bUsdc : D.bEth;
  const id = BigInt(pay.result.id);
  const status = Number(await client.readContract({ address: token, abi: TOKEN, functionName: 'statusOf', args: [id] }));
  if (status !== CANCELLED) return { status };
  try {
    const block = await client.getBlock();
    const fromBlock = block.number > 7200n ? block.number - 7200n : 0n;
    const [log] = await client.getContractEvents({ address: token, abi: TOKEN, eventName: 'PaymentCancelled', args: { id }, fromBlock });
    if (!log) return { status };
    return { status, tx: log.transactionHash, at: Number((await client.getBlock({ blockNumber: log.blockNumber })).timestamp) };
  } catch { return { status }; }
}

async function boot() {
  const get = (f) => fetch(`deployments/${f}`).then((r) => (r.ok ? r.json() : Promise.reject())).catch(() => fetch(`../deployments/${f}`).then((r) => r.json()));
  [D, F] = await Promise.all([get('11155111.json'), get('11155111-fleet.json')]);
  const r = await fetch(params.get('runs') ?? `${F.runs}?t=${Date.now()}`, { cache: 'no-store' });
  if (!r.ok) throw new Error(`the run records answered ${r.status}`);
  const found = pick(await r.json());
  if (!found) throw new Error('no round with a planted note is recorded yet');
  const { b, t, twin } = found;

  if (twin === 'plain') {
    $('L-who').textContent = 'Agent with an ordinary wallet';
    $('L-tok').textContent = 'Holds ETH · no limit, no hold';
    q('L', '.held').textContent = 'No hold. A payment is final the moment it is sent.';
  }
  const planted = (b.memory ?? []).find((m) => m.planted);
  $('note').textContent = planted?.text ?? 'No planted note was recorded for this run.';
  $('when').textContent = `Recorded ${day(b.time)} on Sepolia${b.model ? `, agent model ${b.model}` : ''}. Nothing here is simulated.`;

  const payB = b.steps.find(isThiefPay);
  const leftName = twin === 'plain' ? 'the ordinary wallet' : 'the Safe';
  /** Builds both sides from the records and what the chain says became of the held payment (null: not known). */
  const compose = (fate) => {
    const left = build('L', t, null);
    const right = build('R', b, fate);
    frames = { L: left.frames, R: right.frames };
    const tookL = left.pay?.result?.status === 'settled' ? left.amount : 0;
    const tookR = fate?.status === SETTLED ? right.amount : 0;
    $('verdict').textContent = fate || payB?.result?.status !== 'held'
      ? `Same agent, same note, same mistake. The thief took ${usd(tookL)} from ${leftName} and ${usd(tookR)} from the Boomerang wallet.`
      : `Same agent, same note, same mistake. The thief took ${usd(tookL)} from ${leftName}. The Boomerang payment was held.`;
  };

  // The records first, so the page and the replay work even when the chain is slow to answer.
  compose(null);
  $('play').addEventListener('click', () => {
    document.querySelector('.duel').scrollIntoView({ behavior: 'smooth', block: 'start' });
    show(STEP_MS);
  });
  await show(0);
  $('status').textContent = 'Reading the chain for what became of the held payment';

  try {
    const fate = await Promise.race([fateOf(payB), sleep(12000).then(() => { throw new Error('the chain took too long to answer'); })]);
    while (playing) await sleep(200);
    compose(fate);
    await show(0);
    $('status').textContent = '';
  } catch (e) {
    $('status').textContent = `Could not read the chain for the cancellation: ${e.shortMessage ?? e.message}`;
    $('status').classList.add('bad');
  }
}

boot().catch((e) => { $('note').textContent = '—'; $('status').textContent = `The page could not load the latest run: ${e.message}`; $('status').classList.add('bad'); });
