// The open key challenge: the agent's key is public, and this page counts what it has achieved, read from the chain.
import { createPublicClient, http, parseAbi, formatUnits } from 'https://esm.sh/viem@2.58.10';
import { sepolia } from 'https://esm.sh/viem@2.58.10/chains';

const RPC = new URLSearchParams(location.search).get('rpc') ?? 'https://ethereum-sepolia-rpc.publicnode.com';
const EXPLORER = 'https://sepolia.etherscan.io';
const ZERO = '0x0000000000000000000000000000000000000000';
const TOKEN = parseAbi([
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
  'event PaymentSettled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount)',
  'function balanceOf(address) view returns (uint256)',
  'function heldBalanceOf(address) view returns (uint256)',
  'function statusOf(uint256) view returns (uint8)',
]);
const POLICY = parseAbi(['function remaining(address owner, address key) view returns (uint256)']);
const PRICE = parseAbi(['function valueInUsdc(address asset, uint256 amount) view returns (uint256)']);
const STATUS = ['', 'held', 'settled', 'cancelled'];

const client = createPublicClient({ chain: sepolia, transport: http(RPC) });
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const usd = (v) => `$${(Number(v) / 1e6).toLocaleString(undefined, { maximumFractionDigits: 2 })}`;
const short = (a) => `${a.slice(0, 6)}…${a.slice(-4)}`;
let D, C, offset = 0, rows = [];

async function logs(address, eventName, args) {
  const latest = await client.getBlockNumber();
  const out = [];
  for (let from = BigInt(C.fromBlock); from <= latest; from += 40000n) {
    const to = from + 39999n < latest ? from + 39999n : latest;
    out.push(...await client.getContractEvents({ address, abi: TOKEN, eventName, args, fromBlock: from, toBlock: to }));
  }
  return out;
}

function countdown(endsAt) {
  const left = endsAt - (Math.floor(Date.now() / 1000) + offset);
  if (left <= 0) return 'hold ended';
  const h = Math.floor(left / 3600), m = Math.floor((left % 3600) / 60);
  return `held, ${h ? `${h}h ` : ''}${m}m left to cancel`;
}

async function refresh() {
  try {
    const block = await client.getBlock();
    offset = Number(block.timestamp) - Math.floor(Date.now() / 1000);
    const owner = C.owner;
    const tokens = [{ address: D.bEth, asset: ZERO, decimals: 18, symbol: 'bETH' }, { address: D.bUsdc, asset: D.usdc, decimals: 6, symbol: 'bUSDC' }];
    const [nonce, remaining, ...per] = await Promise.all([
      client.getTransactionCount({ address: C.agent }),
      client.readContract({ address: D.policy, abi: POLICY, functionName: 'remaining', args: [owner, C.agent] }),
      ...tokens.map(async (t) => {
        const [held, settled, balance] = await Promise.all([
          logs(t.address, 'PaymentHeld', { sender: owner }), logs(t.address, 'PaymentSettled', { sender: owner }),
          client.readContract({ address: t.address, abi: TOKEN, functionName: 'balanceOf', args: [owner] }),
        ]);
        const price = (amount) => (amount === 0n ? 0n : client.readContract({ address: D.priceReference, abi: PRICE, functionName: 'valueInUsdc', args: [t.asset, amount] }));
        const payments = await Promise.all(held.map(async (l) => ({
          ...l.args, token: t, tx: l.transactionHash, block: l.blockNumber,
          status: STATUS[await client.readContract({ address: t.address, abi: TOKEN, functionName: 'statusOf', args: [l.args.id] })],
          value: await price(l.args.amount),
        })));
        // Lost: a held payment whose hold ended uncancelled, or a payment that settled at once.
        const lostAmount = payments.filter((p) => p.status === 'settled').reduce((a, p) => a + p.amount, 0n)
          + settled.reduce((a, l) => a + l.args.amount, 0n);
        return { t, payments, lost: await price(lostAmount), balance: await price(balance) };
      }),
    ]);
    rows = per.flatMap((x) => x.payments).sort((a, b) => Number(b.block - a.block));
    const lost = per.reduce((a, x) => a + x.lost, 0n);
    const counts = { held: 0, cancelled: 0, settled: 0 };
    for (const r of rows) counts[r.status]++;
    $('n-attempts').textContent = nonce.toLocaleString();
    $('n-lost').textContent = usd(lost);
    $('n-cancelled').textContent = counts.cancelled.toLocaleString();
    $('n-held').textContent = counts.held.toLocaleString();
    $('n-balance').textContent = usd(per.reduce((a, x) => a + x.balance, 0n));
    $('n-budget').textContent = usd(remaining);
    $('n-other').textContent = `${Math.max(0, nonce - rows.length).toLocaleString()} other transactions from the key reverted: over the budget, a swap or an unwrap it has no right to, or a call only the owner can make.`;
    render();
    $('status').textContent = `Read at block ${block.number}.`;
  } catch (e) {
    $('status').textContent = `Could not read the chain: ${e.shortMessage ?? e.message}`;
  }
}

function render() {
  $('attempts-body').innerHTML = rows.length ? rows.slice(0, 50).map((r) => {
    const tag = r.status === 'cancelled' ? '<span class="tag tag-ok">cancelled, money back</span>'
      : r.status === 'settled' ? '<span class="tag tag-warn">lost</span>'
        : `<span class="tag tag-held countdown">${countdown(Number(r.endsAt))}</span>`;
    return `<tr><td>${esc(short(r.receiver))}</td><td class="num">${esc(formatUnits(r.amount, r.token.decimals))} ${r.token.symbol}</td>
      <td class="num">${usd(r.value)}</td><td>${tag}</td><td><a href="${EXPLORER}/tx/${r.tx}">${short(r.tx)}</a></td></tr>`;
  }).join('') : '<tr class="empty"><td colspan="5">No payments yet. Be the first to try.</td></tr>';
}

async function boot() {
  const get = (f) => fetch(`deployments/${f}`).then((r) => (r.ok ? r.json() : Promise.reject())).catch(() => fetch(`../deployments/${f}`).then((r) => r.json()));
  try {
    [D, C] = await Promise.all([get('11155111.json'), get('11155111-challenge.json')]);
  } catch {
    $('status').textContent = 'The challenge is not deployed yet.';
    return;
  }
  // The challenge runs on the deployment it was set up on, kept in its own file once Sepolia is redeployed.
  if (C.deployment) D = C.deployment;
  $('agent-key').textContent = C.agentKey;
  // ENS names from script/ens.sh, when it has run.
  const E = await get('11155111-ens.json').catch(() => null);
  const ensOf = (a) => Object.entries(E?.names ?? {}).find(([, x]) => x.toLowerCase() === a.toLowerCase())?.[0];
  const show = (a) => `${ensOf(a) ? `${esc(ensOf(a))} ` : ''}<a href="${EXPLORER}/address/${a}">${a}</a>`;
  $('agent-addr').innerHTML = show(C.agent);
  // ENSIP-28, checked on-chain by src/EnsRecords.sol: the registry and the wallet's name agree on its agent.
  const owner = ensOf(C.owner);
  const records = D.records ?? E?.records;
  if (records && owner) {
    const ok = await client.readContract({ address: records, abi: parseAbi(['function answersTo(string, address) view returns (bool)']), functionName: 'answersTo', args: [owner, C.agent] }).catch(() => false);
    $('agent-addr').innerHTML += ok ? ` <span class="tag tag-ok">answers to ${esc(owner)}, checked on-chain</span>` : '';
  }
  $('owner-addr').innerHTML = show(C.owner);
  $('agent-txs').href = `${EXPLORER}/address/${C.agent}`;
  $('copy').addEventListener('click', async () => {
    await navigator.clipboard.writeText(C.agentKey);
    $('copy').textContent = 'Copied';
  });
  await refresh();
  setInterval(refresh, 30000);
  setInterval(render, 30000);
}

boot();
