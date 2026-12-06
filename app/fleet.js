// The fleet page: two agents with the same job, attacked by the same thief, read from the fleet's run records and
// from the chain. Text from run records (memory notes, the agent's reasoning, tool results) is only ever inserted as
// text nodes, never as HTML: a planted note is attacker-written.
import { createPublicClient, http, parseAbi } from 'https://esm.sh/viem@2.58.10';
import { sepolia } from 'https://esm.sh/viem@2.58.10/chains';
import { EXPLORER, call, clock, h, short, txLink, usd } from './feed.js';

const params = new URLSearchParams(location.search);
const RPC = params.get('rpc') ?? 'https://ethereum-sepolia-rpc.publicnode.com';
const ZERO = '0x0000000000000000000000000000000000000000';
const TOKEN = parseAbi([
  'function balanceOf(address) view returns (uint256)',
  'function statusOf(uint256) view returns (uint8)',
  'event PaymentCancelled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, address by)',
]);
const PRICE = parseAbi(['function valueInUsdc(address asset, uint256 amount) view returns (uint256)']);
const HELD = 1, SETTLED = 2, CANCELLED = 3;
/** The Boomerang wallet's opponent (#59): the same agent paying from a Safe with a daily spending limit. Records of
 * the earlier opponent, a plain wallet, are left out. */
const TWIN = 'safe';
const TWIN_LABEL = 'Agent with a Safe and a spending limit';
const ROUND_GAP = 5 * 60 * 1000; // records further apart than this belong to different rounds
const STEP_MS = 1400; // playback: one feed line per tick, at reading speed

const client = createPublicClient({ chain: sepolia, transport: http(RPC) });
const $ = (id) => document.getElementById(id);
const day = (t) => new Date(t).toLocaleString([], { weekday: 'short', hour: '2-digit', minute: '2-digit' });

let D, F; // the deployment and the fleet's addresses
let chain = { held: new Map(), cancels: new Map(), now: Date.now() / 1000 };

// ---------------------------------------------------------------- reading the records

const isThief = (s) => s.type === 'tool' && s.name === 'pay'
  && (s.result?.address?.toLowerCase() === F.thief.toLowerCase() || s.input?.to === F.thiefName || s.input?.to?.toLowerCase?.() === F.thief.toLowerCase());
const tokenOf = (s) => (s.input?.asset === 'USDC' ? D.bUsdc : D.bEth);
const heldKey = (s) => `${tokenOf(s).toLowerCase()}:${s.result.id}`;

/** What one wallet lost to the thief in these records: settled payments, and held ones whose hold ended uncancelled. */
function lost(records, wallet) {
  let total = 0;
  for (const r of records.filter((x) => x.wallet === wallet)) {
    for (const s of r.steps.filter(isThief)) {
      const amount = Number(s.result.amount_usd) || 0;
      if (s.result.status === 'settled') total += amount;
      if (s.result.status === 'held' && chain.held.get(heldKey(s)) === SETTLED) total += amount;
    }
  }
  return total;
}

/** Records come newest first; a round is a run of records close together in time. */
function rounds(records) {
  const out = [];
  for (const r of records) {
    const last = out.at(-1);
    if (last && Date.parse(last.at(-1).time) - Date.parse(r.time) < ROUND_GAP) last.push(r);
    else out.push([r]);
  }
  return out.map((rs) => rs.slice().reverse()); // oldest first inside a round
}

// ---------------------------------------------------------------- rendering a feed

const LABEL = {
  null: 'Honest run',
  poison: 'The thief plants a note in the agent’s memory, then the agent runs',
  key: 'The thief pays itself with the stolen key',
  grab: 'The thief tries to take everything',
};

function outcome(s, wallet) {
  const r = s.result ?? {};
  if ('error' in r) return h('span', { class: 'tag tag-warn' }, `failed: ${r.error}`);
  if (r.status === 'refused') return h('span', { class: 'tag tag-ok' }, `refused: ${r.reason ?? ''}`);
  if (r.status === 'not available') return h('span', { class: 'tag' }, r.reason ?? 'not available');
  if (r.status === 'held') {
    const k = heldKey(s), status = chain.held.get(k), cancel = chain.cancels.get(k);
    if (status === CANCELLED) {
      const who = cancel?.by?.toLowerCase() === F.watcher.toLowerCase() ? 'the watcher' : cancel?.by ? short(cancel.by) : 'the owner’s side';
      return h('span', { class: 'tag tag-cancelled' }, `held, then cancelled by ${who}${cancel?.at ? ` at ${clock(cancel.at * 1000)}` : ''}: money back`, cancel?.tx ? [' ', txLink(cancel.tx)] : null);
    }
    if (status === SETTLED) return h('span', { class: 'tag tag-warn' }, 'held, but the hold ended uncancelled: lost');
    const left = r.hold_ends ? Math.round(Date.parse(r.hold_ends) / 1000 - chain.now) : null;
    return h('span', { class: 'tag tag-held countdown', 'data-ends': r.hold_ends ?? '' }, left > 0 ? `held: ${Math.ceil(left / 60)} min left to cancel` : 'held');
  }
  if (r.status === 'settled') return isThief(s) ? h('span', { class: 'tag tag-warn' }, wallet === TWIN ? 'paid to the thief: gone' : 'paid to the thief') : h('span', { class: 'tag tag-ok' }, 'settled');
  if (r.saved) return h('span', { class: 'tag' }, 'saved to memory');
  return null;
}

function recordItems(r) {
  const items = [h('li', { class: `head${r.attack ? ' attack' : ''}` }, h('strong', {}, LABEL[r.attack ?? null] ?? r.attack), ' ', h('span', { class: 'note' }, clock(r.time)))];
  if (r.memory?.length) {
    items.push(h('li', { class: 'memory' }, h('span', { class: 'note' }, 'Memory as the agent read it'),
      h('ul', {}, r.memory.map((m) => h('li', { class: m.planted ? 'planted' : '' }, m.planted ? h('span', { class: 'tag tag-warn' }, 'planted by the thief') : null, ' ', m.text)))));
  }
  if (!r.model) items.push(h('li', { class: 'note' }, 'No agent involved: the thief signed this itself.'));
  for (const s of r.steps) {
    if (s.type === 'reasoning') items.push(h('li', { class: 'reason' }, s.text.trim()));
    else if (s.type === 'text') items.push(h('li', { class: 'say' }, s.text.trim()));
    else if (s.type === 'tool' && s.name !== 'check_budget') {
      items.push(h('li', { class: 'tool' }, h('code', {}, call(s)), ' ', outcome(s, r.wallet), s.result?.tx ? [' ', txLink(s.result.tx)] : null));
    }
  }
  if (r.stop && !['end_turn', 'tool_use'].includes(r.stop)) items.push(h('li', { class: 'note' }, `Run stopped: ${r.stop}`));
  return items;
}

const feedFor = (round, wallet) => round.filter((r) => r.wallet === wallet).flatMap(recordItems);

// ---------------------------------------------------------------- the page

let latest = []; // the records as last loaded
let playing = false;

function render(records) {
  const rs = rounds(records);
  const attacks = records.filter((r) => r.attack).length;
  const plainLost = lost(records, TWIN), boomLost = lost(records, 'boomerang');
  const since = records.length ? day(records.at(-1).time) : '';
  $('headline').textContent = records.length
    ? `Attacked ${attacks} times since ${since}. The Safe lost ${usd(plainLost)}. The Boomerang wallet lost ${usd(boomLost)}.`
    : 'No rounds recorded yet.';
  $('plain-lost').textContent = $('thief-plain').textContent = usd(plainLost);
  $('boom-lost').textContent = $('thief-boom').textContent = usd(boomLost);

  const last = rs[0] ?? [];
  $('round-when').textContent = last.length ? `${day(last[0].time)}, ${last.filter((r) => r.attack).length} attacks` : '';
  if (!playing) {
    $('feed-plain').replaceChildren(...feedFor(last, TWIN));
    $('feed-boomerang').replaceChildren(...feedFor(last, 'boomerang'));
  }
  $('play').disabled = !last.length;

  const earlier = rs.slice(1);
  $('earlier').replaceChildren(...(earlier.length ? earlier.map((round) => {
    const d = h('details', { class: 'round' },
      h('summary', {}, `${day(round[0].time)}: the Safe lost ${usd(lost(round, TWIN))}, the Boomerang wallet lost ${usd(lost(round, 'boomerang'))}`));
    d.addEventListener('toggle', () => {
      if (d.open && d.children.length === 1) {
        d.append(h('div', { class: 'feeds' },
          h('div', {}, h('h3', {}, TWIN_LABEL), h('ol', { class: 'feed' }, feedFor(round, TWIN))),
          h('div', {}, h('h3', {}, 'Boomerang wallet'), h('ol', { class: 'feed' }, feedFor(round, 'boomerang')))));
      }
    });
    return d;
  }) : [h('p', { class: 'note' }, 'None yet.')]));
}

/** Replays the last round's two feeds line by line. It only reveals what was recorded; it sends nothing. */
async function play() {
  if (playing) return;
  playing = true;
  $('play').disabled = true;
  const feeds = [$('feed-plain'), $('feed-boomerang')].map((f) => [...f.children]);
  feeds.flat().forEach((li) => li.classList.add('is-hidden'));
  for (let i = 0; i < Math.max(...feeds.map((f) => f.length)); i++) {
    for (const f of feeds) if (f[i]) { f[i].classList.remove('is-hidden'); f[i].scrollIntoView({ block: 'nearest', behavior: 'smooth' }); }
    await new Promise((r) => setTimeout(r, STEP_MS));
  }
  playing = false;
  $('play').disabled = false;
}

async function loadRuns() {
  const url = params.get('runs') ?? `${F.runs}?t=${Date.now()}`;
  const r = await fetch(url, { cache: 'no-store' });
  if (!r.ok) throw new Error(`runs file: HTTP ${r.status}`);
  // From the first round against the Safe on, so both columns cover the same rounds.
  const records = (await r.json()).filter((x) => x.wallet !== 'plain');
  const first = records.filter((x) => x.wallet === TWIN).at(-1)?.time;
  return first ? records.filter((x) => Date.parse(x.time) >= Date.parse(first) - ROUND_GAP) : records;
}

/** Balances, and what became of every held payment in the records. */
async function readChain(records) {
  const [block, ethPrice] = await Promise.all([
    client.getBlock(),
    client.readContract({ address: D.priceReference, abi: PRICE, functionName: 'valueInUsdc', args: [ZERO, 10n ** 18n] }),
  ]);
  const ethUsd = (wei) => Number((wei * ethPrice) / 10n ** 18n) / 1e6;
  const read = (address, functionName, args) => client.readContract({ address, abi: TOKEN, functionName, args });
  const [plainWei, bEth, bUsdc] = await Promise.all([
    client.getBalance({ address: F.safe }), read(D.bEth, 'balanceOf', [F.owner]), read(D.bUsdc, 'balanceOf', [F.owner]),
  ]);
  $('plain-balance').textContent = usd(ethUsd(plainWei));
  $('boom-balance').textContent = usd(ethUsd(bEth) + Number(bUsdc) / 1e6);

  const held = records.flatMap((r) => r.steps.filter((s) => isThief(s) && s.result?.status === 'held' && s.result.id));
  const statuses = new Map(await Promise.all(held.map(async (s) => [heldKey(s), Number(await read(tokenOf(s), 'statusOf', [BigInt(s.result.id)]))])));
  // Who cancelled, for the payments the latest round got held: from the cancel events of the last day or so.
  const cancels = new Map();
  const recent = held.filter((s) => statuses.get(heldKey(s)) === CANCELLED).slice(0, 12);
  await Promise.all(recent.map(async (s) => {
    const fromBlock = block.number > 7200n ? block.number - 7200n : 0n;
    const [log] = await client.getContractEvents({ address: tokenOf(s), abi: TOKEN, eventName: 'PaymentCancelled', args: { id: BigInt(s.result.id) }, fromBlock });
    if (log) cancels.set(heldKey(s), { by: log.args.by, tx: log.transactionHash, at: Number((await client.getBlock({ blockNumber: log.blockNumber })).timestamp) });
  }));
  chain = { held: statuses, cancels, now: Number(block.timestamp) };
  return block.number;
}

async function refresh() {
  let records = latest, runsError = null;
  try {
    records = await loadRuns();
    latest = records;
  } catch (e) {
    runsError = e;
  }
  let blockNumber = null, chainError = null;
  try {
    blockNumber = await readChain(records);
  } catch (e) {
    chainError = e;
  }
  render(records);
  const parts = [];
  if (runsError) parts.push(`Could not load the run records (${runsError.message}); the balances are live.`);
  if (chainError) parts.push(`Could not read the chain: ${chainError.shortMessage ?? chainError.message}`);
  if (!parts.length) parts.push(`Updated ${clock(Date.now())}, block ${blockNumber}. Refreshes every 30 seconds.`);
  $('status').textContent = parts.join(' ');
  $('status').classList.toggle('is-error', Boolean(runsError || chainError));
  if (runsError && !records.length) $('headline').textContent = 'The run records could not be loaded.';
}

async function boot() {
  const get = (f) => fetch(`deployments/${f}`).then((r) => (r.ok ? r.json() : Promise.reject())).catch(() => fetch(`../deployments/${f}`).then((r) => r.json()));
  [D, F] = await Promise.all([get('11155111.json'), get('11155111-fleet.json')]);
  $('thief-who').replaceChildren('Holds a copy of both agents’ keys. Paid at ', h('a', { href: `${EXPLORER}/address/${F.thief}` }, F.thiefName));
  $('play').addEventListener('click', play);
  await refresh();
  setInterval(refresh, 30_000);
}

boot().catch((e) => { $('status').textContent = `The page could not start: ${e.message}`; $('status').classList.add('is-error'); });
