// The Hedera tab on the try-it page: the guardian's audit log, read live from the Hedera mirror node.
// On Hedera testnet the watcher runs as a guardian (watcher/src/guardian.js) and writes each decision to a Hedera
// Consensus Service topic (watcher/src/hcs.js). Message text is inserted as text nodes only, never as HTML.
import { h } from './feed.js';

const MIRROR = 'https://testnet.mirrornode.hedera.com';
const SCAN = 'https://hashscan.io/testnet';
const $ = (id) => document.getElementById(id);
const short = (a) => (typeof a === 'string' && a.length > 12 ? `${a.slice(0, 6)}…${a.slice(-4)}` : String(a ?? ''));
const when = (ts) => new Date(Number(ts.split('.')[0]) * 1000).toLocaleString([], { weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' });
const BY = { model: 'Claude decided', score: 'The score decided', floor: 'The hard limit decided' };
let loaded = false;

function decode(b64) {
  try { return JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(b64), (c) => c.charCodeAt(0)))); } catch { return null; }
}

function row(m, tokens) {
  const e = decode(m.message);
  const link = h('a', { class: 'tx', href: `${SCAN}/transaction/${m.consensus_timestamp}`, target: '_blank', rel: 'noopener' }, `Message ${m.sequence_number} on HashScan ↗`);
  if (!e) return h('li', { class: 'tool' }, `Message ${m.sequence_number}, ${when(m.consensus_timestamp)}: not a decision entry. `, link);
  const cancelled = e.action === 'cancel';
  const unit = tokens[String(e.token).toLowerCase()] ?? 'tokens';
  const amount = unit === 'USDC' ? `$${e.amount}` : `${e.amount} ${unit}`;
  const f = e.features ?? {};
  const facts = [
    e.score != null ? `score ${e.score}` : null,
    f.amountZ != null ? `${Number(f.amountZ).toFixed(1)} deviations from the usual amount` : null,
    f.newReceiver ? 'a receiver never paid before' : null,
    e.model ? `model ${e.model}` : null,
  ].filter(Boolean).join(' · ');
  return h('li', { class: cancelled ? 'tool log-cancel' : 'tool log-allow' },
    h('span', { class: `tag ${cancelled ? 'tag-warn' : 'tag-ok'}` }, cancelled ? 'cancelled' : 'let through'), ' ',
    h('strong', {}, `${amount} to ${short(e.receiver)}`), ' ',
    h('span', { class: 'note' }, `${when(m.consensus_timestamp)} · ${BY[e.by] ?? e.by ?? ''}`),
    e.reason ? h('p', { class: 'log-reason' }, `“${e.reason}”`) : null,
    facts ? h('p', { class: 'note' }, facts) : null,
    link);
}

async function load() {
  if (loaded) return;
  loaded = true;
  const status = $('hedera-status'), list = $('hedera-log');
  status.textContent = 'Reading the topic from the Hedera mirror node';
  try {
    const topic = (await fetch('deployments/296-hcs.txt').then((r) => (r.ok ? r.text() : Promise.reject())).catch(() => '0.0.11745859')).trim() || '0.0.11745859';
    const D = await fetch('deployments/296.json').then((r) => (r.ok ? r.json() : {})).catch(() => ({}));
    const tokens = {};
    if (D.bUsdc) tokens[D.bUsdc.toLowerCase()] = 'USDC';
    if (D.bWhbar) tokens[D.bWhbar.toLowerCase()] = 'HBAR';
    $('hedera-topic').replaceChildren(h('a', { href: `${SCAN}/topic/${topic}`, target: '_blank', rel: 'noopener' }, `Topic ${topic} on HashScan ↗`));
    const r = await fetch(`${MIRROR}/api/v1/topics/${topic}/messages?order=desc&limit=50`);
    if (!r.ok) throw new Error(`the mirror node answered ${r.status}`);
    const { messages = [] } = await r.json();
    list.replaceChildren(...messages.map((m) => row(m, tokens)));
    const n = messages.length;
    status.textContent = n ? `${n} decision${n === 1 ? '' : 's'}, newest first, read just now from Hedera.` : 'The topic has no messages yet.';
  } catch (e) {
    loaded = false;
    status.textContent = `Could not read the Hedera log: ${e.message}. Open the topic on HashScan instead.`;
    status.classList.add('is-error');
  }
}

function show(which) {
  const hedera = which === 'hedera';
  $('view-sepolia').hidden = hedera;
  $('view-hedera').hidden = !hedera;
  $('tab-sepolia').setAttribute('aria-pressed', String(!hedera));
  $('tab-hedera').setAttribute('aria-pressed', String(hedera));
  if (hedera) load();
}
$('tab-sepolia').addEventListener('click', () => { history.replaceState(null, '', '#'); show('sepolia'); });
$('tab-hedera').addEventListener('click', () => { history.replaceState(null, '', '#hedera'); show('hedera'); });
if (location.hash === '#hedera') show('hedera');
