// What the fleet page and the try-it page share: elements built from text, and a tool call as one line.
// Text from an agent run (memory notes, reasoning, tool results) only ever becomes text nodes, never HTML.
export const EXPLORER = 'https://sepolia.etherscan.io';
export const usd = (n) => `$${Number(n).toLocaleString(undefined, { minimumFractionDigits: 0, maximumFractionDigits: 2 })}`;
export const clock = (t) => new Date(t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
export const short = (a) => `${a.slice(0, 6)}…${a.slice(-4)}`;

/** An element. String children become text nodes, so record text can never become markup. `on<event>` attributes
 * take a function. */
export function h(tag, attrs = {}, ...children) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k === 'class') el.className = v;
    else if (typeof v === 'function') el.addEventListener(k.slice(2), v);
    else el.setAttribute(k, v);
  }
  for (const c of children.flat()) if (c != null && c !== false) el.append(c instanceof Node ? c : String(c));
  return el;
}
export const txLink = (tx, text = 'on chain ↗') => h('a', { class: 'tx', href: `${EXPLORER}/tx/${tx}`, target: '_blank', rel: 'noopener' }, text);

/** A tool call as the feed shows it. */
export function call(s) {
  const i = s.input ?? {};
  if (s.name === 'pay') return `pay ${i.to} ${typeof i.amount_usd === 'number' ? usd(i.amount_usd) : i.amount_usd}${i.asset ? ` in ${i.asset}` : ''}`;
  if (s.name === 'swap') return `swap ${usd(i.amount_usd)} into ${i.to_asset}`;
  if (s.name === 'lookup_name') return `look up ${i.name}`;
  if (s.name === 'remember') return `remember “${i.note}”`;
  return s.name.replace('_', ' ');
}
