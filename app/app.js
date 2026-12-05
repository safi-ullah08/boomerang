// The owner's page. Every key comes from one secret kept in this browser, derived exactly as script/demo.sh derives
// them: keccak256(abi.encode(secret, label)). Testnet only.
import {
  createPublicClient, createWalletClient, http, parseAbi, encodeAbiParameters, encodeFunctionData, keccak256,
  toFunctionSelector, formatEther, parseEther, formatUnits, parseUnits, isAddress, getAddress, BaseError, namehash,
} from 'https://esm.sh/viem@2.58.10';
import { privateKeyToAccount } from 'https://esm.sh/viem@2.58.10/accounts';
import { sepolia } from 'https://esm.sh/viem@2.58.10/chains';

const RPC = new URLSearchParams(location.search).get('rpc') ?? 'https://ethereum-sepolia-rpc.publicnode.com';
const EXPLORER = 'https://sepolia.etherscan.io';
const ZERO = '0x0000000000000000000000000000000000000000';
const STORE = 'boomerang.';

const ERRORS = [
  'error Rejected()', 'error InsufficientSettled()', 'error AlreadyCancelled()', 'error HoldEnded()', 'error NotOwnerOrWatcher()',
  'error NotRuleKeyOrWatcher()', 'error BadApproval()', 'error ApprovalUsed()', 'error ApprovalExpired()', 'error UnwrapPending()',
  'error NoUnwrapPending()', 'error UnwrapNotReady()', 'error NotAuthorised()', 'error MustWaitOutDelay()', 'error ChangeNotReady()',
  'error AlreadyRegistered()', 'error InvalidKey()', 'error UnknownPayment()',
];
const TOKEN = parseAbi([
  ...ERRORS,
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
  'event PaymentCancelled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, address by)',
  'function balanceOf(address) view returns (uint256)',
  'function heldBalanceOf(address) view returns (uint256)',
  'function statusOf(uint256) view returns (uint8)',
  'function pendingUnwrapOf(address) view returns ((uint256 amount, uint64 readyAt))',
  'function passkeyApprovalDigest((address owner, address token, address recipient, uint256 amount, uint256 nonce, uint64 deadline)) view returns (bytes32)',
  'function unwrapApprovalDigest((address owner, address token, uint256 amount, uint256 nonce, uint64 deadline)) view returns (bytes32)',
  'function wrap(uint256 amount) payable returns (uint256)',
  'function payApproved(address to, uint256 amount, uint256 nonce, uint64 deadline, bytes passkeySig) returns (uint256)',
  'function cancel(uint256 id)',
  'function cancelSince(address sender, uint64 since)',
  'function requestUnwrap(uint256 amount, uint256 nonce, uint64 deadline, bytes passkeySig)',
  'function finishUnwrap()',
  'function cancelUnwrap(address account)',
]);
const ERC20 = parseAbi(['function approve(address, uint256) returns (bool)', 'function balanceOf(address) view returns (uint256)']);
const BUDGET = '(uint256 perWindow, uint64 window, uint256 perPaymentCap, uint64 expiry, bool canPay, bool canSwap, uint256 discretionary, bool refillOnReview)';
const POLICY = parseAbi([
  ...ERRORS,
  'event TrustedSet(address indexed owner, address indexed account, bool trusted)',
  'event TrustedNameSet(address indexed owner, bytes32 indexed node, string name, bool trusted)',
  'function setTrustedName(address owner, string name, bool trusted, bytes[] ruleSignatures)',
  'event DiscretionarySpent(address indexed owner, address indexed key, address indexed recipient, uint256 value)',
  'event ReviewCleared(address indexed owner, address indexed key)',
  `function budgetOf(address owner, address key) view returns (${BUDGET})`,
  'function remaining(address owner, address key) view returns (uint256)',
  'function isTrusted(address owner, address account) view returns (bool)',
  'function changeDigest(address owner, bytes change) view returns (bytes32)',
  `function setBudget(address owner, address key, ${BUDGET} budget, bytes[] ruleSignatures)`,
  'function setTrusted(address owner, address account, bool trusted, bytes[] ruleSignatures)',
  'function clearReview(address owner, address key, bytes passkeySignature)',
]);
const REGISTRY = parseAbi([
  ...ERRORS,
  'event LooseningProposed(uint256 indexed id, address indexed owner, bytes32 changeHash, uint64 readyAt)',
  'event LooseningExecuted(uint256 indexed id, address indexed owner)',
  'function register((uint256 x, uint256 y) passkey, address[] ruleKeys)',
  'function ruleKeysOf(address owner) view returns (address[])',
  'function ownerOfAgentKey(address key) view returns (address)',
  'function isWatcher(address owner, address watcher) view returns (bool)',
  'function changeDigest(address owner, bytes change) view returns (bytes32)',
  'function proposeLoosening(address owner, bytes change, bytes[] ruleSignatures) returns (uint256)',
  'function execute(uint256 id, bytes change)',
  'function addAgentKey(address owner, address key, bytes[] ruleSignatures) returns (uint256)',
  'function appointWatcher(address owner, address watcher, bytes[] ruleSignatures)',
]);
const PRICE = parseAbi(['function valueInUsdc(address asset, uint256 amount) view returns (uint256)']);

const client = createPublicClient({ chain: sepolia, transport: http(RPC) });
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const short = (a) => `${a.slice(0, 6)}…${a.slice(-4)}`;

// ---------------------------------------------------------------- keys and names

let D, keys, wallets, book, chainOffset = 0, data = null;

function derive(secret, label) {
  return keccak256(encodeAbiParameters([{ type: 'uint256' }, { type: 'string' }], [BigInt(secret), label]));
}

function loadKeys(secret) {
  const labels = ['owner', 'agent', 'watcher', 'passkey', 'rule0', 'rule1', 'rule2'];
  keys = Object.fromEntries(labels.map((l) => [l, privateKeyToAccount(derive(secret, l))]));
  wallets = Object.fromEntries(labels.map((l) => [l, createWalletClient({ account: keys[l], chain: sepolia, transport: http(RPC) })]));
  const demo = { seller: 'Trusted seller', unknownSeller: 'Unknown seller', apiSeller: 'API seller', attacker: 'Attacker', stranger: 'Stranger', stranger2: 'Stranger 2' };
  const derived = Object.fromEntries(Object.entries(demo).map(([l, n]) => [privateKeyToAccount(derive(secret, l)).address.toLowerCase(), n]));
  derived[keys.owner.address.toLowerCase()] = 'You';
  derived[keys.agent.address.toLowerCase()] = 'Your agent';
  derived[keys.watcher.address.toLowerCase()] = 'Your watcher';
  book = { ...derived, ...JSON.parse(localStorage.getItem(STORE + 'names') ?? '{}') };
  // ENS names first: they resolve on-chain, so they work in the trusted list too.
  $('names').innerHTML = [...Object.entries(ensBook), ...Object.entries(book)].map(([a, n]) => `<option value="${esc(n)}">${esc(short(a))}</option>`).join('');
}

/** ENS names the policy trusts, by the address each resolves to now, then the demo actors' names from
 * deployments/<chain>-ens.json: both shown before the names kept in this browser. */
let ens = {}, ensBook = {};
const nameOf = (a) => ens[a.toLowerCase()] ?? ensBook[a.toLowerCase()] ?? book[a.toLowerCase()];
const isEnsName = (v) => /\.eth$/i.test(v.trim());
/** ENS's UniversalResolver, which the policy also asks: the page and the contract resolve a name the same way. */
const UR = '0xeEeEEEeE14D718C2B47D9923Deab1335E144EeEe';
const URABI = parseAbi(['function resolve(bytes name, bytes data) view returns (bytes, address)']);
const ADDR = parseAbi(['function addr(bytes32 node) view returns (address)']);
const dnsEncode = (name) => `0x${name.split('.').map((l) => { const b = new TextEncoder().encode(l); return b.length.toString(16).padStart(2, '0') + [...b].map((x) => x.toString(16).padStart(2, '0')).join(''); }).join('')}00`;
/** src/EnsRecords.sol: ENSIP-28 (who an agent answers to) and ENSIP-31 (what a name takes), checked on-chain. */
let RECORDS = null;
const RECORDS_ABI = parseAbi([
  'function answersTo(string ownerName, address agentKey) view returns (bool)',
  'function watchesFor(string ownerName, address watcher) view returns (bool)',
  'function paymentPreference(string name) view returns (uint256[] chainIds, address[] assets)',
]);
const ensNameOf = (a) => ens[a.toLowerCase()] ?? ensBook[a.toLowerCase()];
/** The ENSIP-28 check for one of this owner's keys, as a short phrase, or '' when the owner has no ENS name. */
async function vouched(fn, key) {
  const name = ensNameOf(keys.owner.address);
  if (!RECORDS || !name) return '';
  const ok = await client.readContract({ address: RECORDS, abi: RECORDS_ABI, functionName: fn, args: [name, key] }).catch(() => false);
  return ok ? `<span class="tag tag-ok">listed by ${esc(name)}, with its consent</span>` : `<span class="tag tag-warn">not listed by ${esc(name)}</span>`;
}
/** The recipient's ENSIP-31 payment preference for `t`, as a short phrase for the passkey prompt. */
async function preference(to, t) {
  const name = ensNameOf(to);
  if (!RECORDS || !name) return 'no ENS name, so no published preference';
  const [chainIds, assets] = await client.readContract({ address: RECORDS, abi: RECORDS_ABI, functionName: 'paymentPreference', args: [name] }).catch(() => [[], []]);
  const here = assets.filter((_, i) => chainIds[i] === BigInt(sepolia.id));
  if (!here.length) return `${esc(name)} publishes no preference`;
  if (here.some((a) => a.toLowerCase() === t.address.toLowerCase())) return `yes: ${esc(name)} lists ${t.symbol}`;
  const names = here.map((a) => (a === ZERO ? 'native ETH' : a.toLowerCase() === D.bEth.toLowerCase() ? 'bETH' : a.toLowerCase() === D.bUsdc.toLowerCase() ? 'bUSDC' : short(a)));
  return `<span class="tag tag-warn">not listed: ${esc(name)} prefers ${esc(names.join(', '))}</span>`;
}
/** Zero when the name does not resolve on-chain, as the policy treats it. */
async function ensAddress(name) {
  try {
    const [result] = await client.readContract({ address: UR, abi: URABI, functionName: 'resolve', args: [dnsEncode(name), encodeFunctionData({ abi: ADDR, functionName: 'addr', args: [namehash(name)] })] });
    return result.length === 66 ? getAddress(`0x${result.slice(26)}`) : ZERO;
  } catch { return ZERO; }
}
async function lookup(input) {
  if (!isEnsName(input)) return resolve(input);
  const a = await ensAddress(input.trim().toLowerCase());
  if (a === ZERO) throw new Error(`${input} does not resolve to an address`);
  return a;
}
/** A name where one exists, the address beside it in small type. */
const who = (a) => (nameOf(a) ? `${esc(nameOf(a))} <span class="addr" title="${a}">${short(a)}</span>` : `<span class="addr" title="${a}">${short(a)}</span>`);
function resolve(input) {
  const v = input.trim();
  if (isAddress(v)) return getAddress(v);
  const hit = Object.entries(book).find(([, n]) => n.toLowerCase() === v.toLowerCase());
  if (!hit) throw new Error(`No one called "${v}" in your names`);
  return getAddress(hit[0]);
}
function saveName(address, name) {
  const own = JSON.parse(localStorage.getItem(STORE + 'names') ?? '{}');
  own[address.toLowerCase()] = name;
  localStorage.setItem(STORE + 'names', JSON.stringify(own));
  book[address.toLowerCase()] = name;
}

// ---------------------------------------------------------------- tokens and amounts

const tok = (k) => (k === 'eth'
  ? { key: 'eth', address: D.bEth, symbol: 'bETH', asset: ZERO, decimals: 18 }
  : { key: 'usdc', address: D.bUsdc, symbol: 'bUSDC', asset: D.usdc, decimals: 6 });
const tokByAddress = (a) => (a.toLowerCase() === D.bEth.toLowerCase() ? tok('eth') : tok('usdc'));
const fmt = (t, v) => `${Number(formatUnits(v, t.decimals)).toLocaleString(undefined, { maximumSignificantDigits: 6 })} ${t.symbol}`;
const usd = (v) => `$${(Number(v) / 1e6).toLocaleString(undefined, { maximumFractionDigits: 2 })}`;
const now = () => Math.floor(Date.now() / 1000) + chainOffset;

// ---------------------------------------------------------------- status, activity

function status(text, error = false) {
  $('status').textContent = text;
  $('status').classList.toggle('is-error', error);
}
function activity() { return JSON.parse(localStorage.getItem(`${STORE}activity.${keys.owner.address}`) ?? '[]'); }
function record(entry) {
  const list = [entry, ...activity()].slice(0, 100);
  localStorage.setItem(`${STORE}activity.${keys.owner.address}`, JSON.stringify(list));
  renderActivity();
}
function reason(e) {
  if (e instanceof BaseError) {
    const named = e.walk((x) => x?.data?.errorName);
    return named?.data?.errorName ?? e.shortMessage;
  }
  return e.message ?? String(e);
}

/** One transaction from one of the page's keys: simulated first, so a refusal names its reason before any gas. */
async function send(label, from, address, abi, functionName, args, value) {
  status(`${label}: sending`);
  try {
    const { request, result } = await client.simulateContract({ account: keys[from], address, abi, functionName, args, value });
    const hash = await wallets[from].writeContract(request);
    status(`${label}: waiting for the block`);
    const receipt = await client.waitForTransactionReceipt({ hash });
    const ok = receipt.status === 'success';
    record({ time: Date.now(), label, ok, hash });
    status(ok ? `${label}: done` : `${label}: reverted`, !ok);
    await refresh(receipt.blockNumber);
    return { ok, result };
  } catch (e) {
    record({ time: Date.now(), label, ok: false, reason: reason(e) });
    status(`${label}: ${reason(e)}`, true);
    return { ok: false };
  }
}

async function busy(button, fn) {
  button.setAttribute('aria-busy', 'true');
  button.disabled = true;
  try { await fn(); } finally { button.disabled = false; button.removeAttribute('aria-busy'); }
}

// ---------------------------------------------------------------- the passkey prompt

/** Shows exactly what is being approved, with names from the trusted list, and resolves true only on Approve. */
function approve(what, detail) {
  const dlg = $('passkey');
  $('pk-what').innerHTML = what;
  $('pk-detail').innerHTML = detail.map(([k, v]) => `<dt>${esc(k)}</dt><dd>${v}</dd>`).join('');
  dlg.showModal();
  return new Promise((done) => dlg.addEventListener('close', () => done(dlg.returnValue === 'yes'), { once: true }));
}
const nonce = () => BigInt(keccak256(crypto.getRandomValues(new Uint8Array(32)))) >> 8n;

// ---------------------------------------------------------------- rule changes

const fn = (abi, name) => abi.find((x) => x.type === 'function' && x.name === name);
/** The bytes a setter's signatures cover: its selector and every argument but the signature array. */
const changeOf = (abi, name, args) => {
  const f = fn(abi, name);
  return toFunctionSelector(f) + encodeAbiParameters(f.inputs.slice(0, -1), args).slice(2);
};
async function quorum(digest) {
  return Promise.all([keys.rule0.sign({ hash: digest }), keys.rule1.sign({ hash: digest })]);
}
function pendingList() { return JSON.parse(localStorage.getItem(`${STORE}pending.${keys.owner.address}`) ?? '[]'); }
function savePending(list) { localStorage.setItem(`${STORE}pending.${keys.owner.address}`, JSON.stringify(list)); }

/** A policy change: applied at once with two rule-key signatures if it tightens, otherwise proposed to the registry
 * to wait out the loosening delay. The policy decides which, never this page. */
async function policyChange(label, name, args) {
  const owner = keys.owner.address;
  const direct = changeOf(POLICY, name, args);
  const sigs = await quorum(await client.readContract({ address: D.policy, abi: POLICY, functionName: 'changeDigest', args: [owner, direct] }));
  try {
    await client.simulateContract({ account: keys.owner, address: D.policy, abi: POLICY, functionName: name, args: [...args, sigs] });
    return send(label, 'owner', D.policy, POLICY, name, [...args, sigs]);
  } catch (e) {
    if (reason(e) !== 'MustWaitOutDelay') { status(`${label}: ${reason(e)}`, true); return { ok: false }; }
  }
  const change = encodeAbiParameters([{ type: 'address' }, { type: 'bytes' }],
    [D.policy, encodeFunctionData({ abi: POLICY, functionName: name, args: [...args, []] })]);
  return propose(label, change);
}
async function propose(label, change) {
  const owner = keys.owner.address;
  const sigs = await quorum(await client.readContract({ address: D.registry, abi: REGISTRY, functionName: 'changeDigest', args: [owner, change] }));
  const r = await send(`${label} (proposed)`, 'owner', D.registry, REGISTRY, 'proposeLoosening', [owner, change, sigs]);
  if (r.ok) savePending([...pendingList(), { id: String(r.result), change, label, readyAt: now() + Number(D.delay) }]);
  renderPending();
  return r;
}
/** A change to the registry itself (adding the agent key), which always waits. */
async function registryChange(label, name, args) {
  const owner = keys.owner.address;
  const change = encodeAbiParameters([{ type: 'address' }, { type: 'bytes' }], [D.registry, changeOf(REGISTRY, name, args)]);
  const sigs = await quorum(await client.readContract({ address: D.registry, abi: REGISTRY, functionName: 'changeDigest', args: [owner, change] }));
  const r = await send(label, 'owner', D.registry, REGISTRY, name, [...args, sigs]);
  if (r.ok && r.result !== undefined) {
    savePending([...pendingList(), { id: String(r.result), change, label, readyAt: now() + Number(D.delay) }]);
    renderPending();
  }
  return r;
}

// ---------------------------------------------------------------- reading the chain

async function logs(address, abi, eventName, args) {
  const latest = await client.getBlockNumber();
  const out = [];
  for (let from = BigInt(D.fromBlock); from <= latest; from += 40000n) {
    const to = from + 39999n < latest ? from + 39999n : latest;
    out.push(...await client.getContractEvents({ address, abi, eventName, args, fromBlock: from, toBlock: to }));
  }
  return out;
}

async function refresh(blockNumber) {
  if (!keys) return;
  const owner = keys.owner.address, agent = keys.agent.address;
  const at = blockNumber ? { blockNumber } : {};
  const read = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args, ...at });
  try {
    const block = await client.getBlock(at);
    chainOffset = Number(block.timestamp) - Math.floor(Date.now() / 1000);
    const [ethOwner, ethAgent, ethWatcher, ruleKeys, agentOwner, isWatcher, budget, remaining] = await Promise.all([
      client.getBalance({ address: owner, ...at }), client.getBalance({ address: agent, ...at }),
      client.getBalance({ address: keys.watcher.address, ...at }),
      read(D.registry, REGISTRY, 'ruleKeysOf', [owner]), read(D.registry, REGISTRY, 'ownerOfAgentKey', [agent]),
      read(D.registry, REGISTRY, 'isWatcher', [owner, keys.watcher.address]),
      read(D.policy, POLICY, 'budgetOf', [owner, agent]), read(D.policy, POLICY, 'remaining', [owner, agent]),
    ]);
    const tokens = await Promise.all(['eth', 'usdc'].map(async (k) => {
      const t = tok(k);
      const [settled, held, unwrap] = await Promise.all([
        read(t.address, TOKEN, 'balanceOf', [owner]), read(t.address, TOKEN, 'heldBalanceOf', [owner]),
        read(t.address, TOKEN, 'pendingUnwrapOf', [owner]),
      ]);
      const value = settled > 0n ? await read(D.priceReference, PRICE, 'valueInUsdc', [t.asset, settled]).catch(() => null) : 0n;
      return { t, settled, held, unwrap, value };
    }));
    const [held, cancelled, trustedEv, disc, cleared, namesEv] = await Promise.all([
      Promise.all([D.bEth, D.bUsdc].map((a) => logs(a, TOKEN, 'PaymentHeld', { sender: owner }))).then((x) => x.flat()),
      Promise.all([D.bEth, D.bUsdc].map((a) => logs(a, TOKEN, 'PaymentCancelled', { sender: owner }))).then((x) => x.flat()),
      logs(D.policy, POLICY, 'TrustedSet', { owner }),
      logs(D.policy, POLICY, 'DiscretionarySpent', { owner }),
      logs(D.policy, POLICY, 'ReviewCleared', { owner }),
      logs(D.policy, POLICY, 'TrustedNameSet', { owner }).catch(() => []), // a policy from before #15 has no names
    ]);
    const names = new Map();
    for (const l of namesEv) names.set(l.args.node, l.args.trusted ? l.args.name : null);
    const trustedNames = await Promise.all([...names].filter(([, n]) => n).map(async ([node, name]) => ({
      name, address: await ensAddress(name),
    })));
    ens = Object.fromEntries(trustedNames.filter((n) => n.address !== ZERO).map((n) => [n.address.toLowerCase(), n.name]));
    const payments = await Promise.all(held.map(async (l) => ({
      t: tokByAddress(l.address), id: l.args.id, receiver: l.args.receiver, amount: l.args.amount, endsAt: Number(l.args.endsAt),
      block: l.blockNumber, status: Number(await read(l.address, TOKEN, 'statusOf', [l.args.id])),
    })));
    const trusted = new Map();
    for (const l of trustedEv) trusted.set(l.args.account.toLowerCase(), l.args.trusted ? l.args.account : null);
    const lastClear = cleared.length ? cleared[cleared.length - 1].blockNumber : -1n;
    data = {
      ethOwner, ethAgent, ethWatcher, registered: ruleKeys.length > 0, agentAdded: agentOwner.toLowerCase() === owner.toLowerCase(),
      isWatcher, budget, remaining, tokens, payments: payments.sort((a, b) => Number(b.id) - Number(a.id)),
      cancelled: cancelled.map((l) => ({ t: tokByAddress(l.address), id: l.args.id, receiver: l.args.receiver, amount: l.args.amount, by: l.args.by, block: l.blockNumber })).reverse(),
      trusted: [...trusted.values()].filter(Boolean),
      trustedNames,
      vouchAgent: await vouched('answersTo', agent),
      vouchWatcher: await vouched('watchesFor', keys.watcher.address),
      discretionary: disc.filter((l) => l.blockNumber > lastClear).map((l) => ({ recipient: l.args.recipient, value: l.args.value, block: l.blockNumber })).reverse(),
    };
    render();
    if (!blockNumber) status('');
  } catch (e) {
    status(`Could not read the chain: ${reason(e)}`, true);
    if (!data) for (const id of ['review-body', 'balances-body', 'trusted-body']) {
      $(id).innerHTML = `<tr class="error"><td colspan="6">Could not load this from the chain. It retries on its own.</td></tr>`;
    }
  }
}

// ---------------------------------------------------------------- rendering

let view = new URLSearchParams(location.hash.split('?')[1] ?? '').get('view') ?? 'held';

function render() {
  const d = data;
  $('who').innerHTML = who(keys.owner.address);
  $('gas').textContent = `${Number(formatEther(d.ethOwner)).toFixed(4)} ETH for gas`;
  $('setup').hidden = d.registered;
  $('setup-addr').textContent = keys.owner.address;
  renderKeys();
  renderReview();
  renderBalances();
  renderRules();
  renderPending();
}

function renderKeys() {
  const d = data;
  const rows = [
    ['Owner', keys.owner.address, d.ethOwner, 'Holds the money, pays gas, cancels', ''],
    ['Agent', keys.agent.address, d.ethAgent, `${d.agentAdded ? 'Spends within the budget' : 'Not added yet'} ${d.vouchAgent ?? ''}`, d.agentAdded ? 'top-agent' : 'add-agent'],
    ['Watcher', keys.watcher.address, d.ethWatcher, `${d.isWatcher ? 'Can only cancel' : 'Not appointed'} ${d.vouchWatcher ?? ''}`, 'top-watcher'],
    ['Passkey', keys.passkey.address, null, 'Approves one payment or unwrap at a time', ''],
    ['Rule keys', keys.rule0.address, null, 'Two of three sign every rule change', ''],
  ];
  $('keys-body').innerHTML = rows.map(([k, a, gas, what, act]) => `<tr><td>${k}</td><td><span class="addr" title="${a}">${a}</span></td>
    <td class="num">${gas === null ? '' : Number(formatEther(gas)).toFixed(4)}</td><td>${what}</td>
    <td>${act === 'add-agent' ? '<button class="btn btn-small" data-act="add-agent">Add the agent key</button>'
      : act ? `<button class="btn btn-small" data-act="${act}">Send it 0.001 ETH</button>` : ''}</td></tr>`).join('');
}

function countdown(endsAt) {
  const left = endsAt - now();
  if (left <= 0) return 'ended';
  const h = Math.floor(left / 3600), m = Math.floor((left % 3600) / 60), s = left % 60;
  return `${h ? `${h}h ` : ''}${h || m ? `${m}m ` : ''}${s}s left`;
}

function renderReview() {
  document.querySelectorAll('.tabs a').forEach((a) => (a.dataset.view === view ? a.setAttribute('aria-current', 'page') : a.removeAttribute('aria-current')));
  document.querySelectorAll('[data-view-only]').forEach((el) => (el.hidden = el.dataset.viewOnly !== view));
  const d = data;
  if (view === 'held') {
    $('review-head').innerHTML = '<tr><th>To</th><th class="num">Amount</th><th>Hold</th><th>State</th><th></th></tr>';
    const rows = d.payments.filter((p) => p.status === 1 && p.endsAt > now());
    $('review-body').innerHTML = rows.length ? rows.map((p) => `<tr>
      <td>${who(p.receiver)}</td><td class="num">${fmt(p.t, p.amount)}</td>
      <td><span class="countdown" data-ends="${p.endsAt}">${countdown(p.endsAt)}</span></td>
      <td><span class="tag tag-held">held</span></td>
      <td><button class="btn btn-small btn-warn" data-cancel="${p.t.key}:${p.id}">Cancel</button></td></tr>`).join('')
      : '<tr class="empty"><td colspan="5">Nothing is held right now. A payment your agent sends to someone off the trusted list shows up here, with the time left to cancel it.</td></tr>';
  } else if (view === 'cancelled') {
    $('review-head').innerHTML = '<tr><th>Was going to</th><th class="num">Amount</th><th>Cancelled by</th><th>State</th></tr>';
    $('review-body').innerHTML = d.cancelled.length ? d.cancelled.map((c) => `<tr>
      <td>${who(c.receiver)}</td><td class="num">${fmt(c.t, c.amount)}</td>
      <td>${c.by.toLowerCase() === c.t.address.toLowerCase() ? 'a batch cancel' : who(c.by)}</td>
      <td><span class="tag tag-cancelled">returned to you</span></td></tr>`).join('')
      : '<tr class="empty"><td colspan="4">No cancelled payments. When you or your watcher cancel one, the money comes back and it is listed here.</td></tr>';
  } else {
    $('review-head').innerHTML = '<tr><th>Paid at once to</th><th class="num">Value</th><th>State</th></tr>';
    $('review-body').innerHTML = d.discretionary.length ? d.discretionary.map((x) => `<tr>
      <td>${who(x.recipient)}</td><td class="num">${usd(x.value)}</td><td><span class="tag tag-ok">final</span></td></tr>`).join('')
      : '<tr class="empty"><td colspan="3">Nothing to review. Payments your agent made at once to new sellers, from the discretionary amount, wait here until you clear them.</td></tr>';
    const total = d.discretionary.reduce((s, x) => s + x.value, 0n);
    $('disc-note').textContent = d.discretionary.length ? `${usd(total)} paid at once since the last review. Clearing refills the discretionary amount.` : '';
    $('clear-review').disabled = d.discretionary.length === 0;
  }
}

function renderBalances() {
  $('balances-body').innerHTML = data.tokens.map(({ t, settled, held, unwrap, value }) => {
    let u = '<span class="note">none</span>';
    if (unwrap.amount > 0n) {
      const ready = Number(unwrap.readyAt) <= now();
      u = `${fmt(t, unwrap.amount)} <span class="countdown" data-ends="${unwrap.readyAt}">${countdown(Number(unwrap.readyAt))}</span>
        ${ready ? `<button class="btn btn-small btn-primary" data-finish="${t.key}">Finish</button>` : ''}
        <button class="btn btn-small btn-warn" data-cancel-unwrap="${t.key}" ${data.isWatcher ? '' : 'disabled title="Appoint the watcher first"'}>Cancel</button>`;
    }
    return `<tr><td>${t.symbol}</td><td class="num">${fmt(t, settled)}</td><td class="num">${fmt(t, held)}</td>
      <td class="num">${value === null ? '' : usd(value)}</td><td>${u}</td></tr>`;
  }).join('');
}

function renderRules() {
  const b = data.budget;
  if (!data.agentAdded) {
    $('budget-now').textContent = 'Add the agent key first (under Keys). Until then nothing can spend for you.';
  } else if (b.perWindow === 0n) {
    $('budget-now').textContent = 'Your agent has no budget yet, so it cannot spend.';
  } else {
    const until = new Date(Number(b.expiry) * 1000).toLocaleDateString();
    $('budget-now').innerHTML = `Your agent can spend <strong>${usd(b.perWindow)}</strong> a ${b.window === 604800n ? 'week' : b.window === 86400n ? 'day' : `${b.window}s window`}, until ${esc(until)}. <strong>${usd(data.remaining)}</strong> is left in this window.`;
  }
  if (!$('budget-form').dataset.touched && b.perWindow > 0n) {
    $('b-amount').value = Number(b.perWindow) / 1e6;
    $('b-window').value = String(b.window);
    $('b-until').value = new Date(Number(b.expiry) * 1000).toISOString().slice(0, 10);
    $('b-disc').value = Number(b.discretionary) / 1e6;
    $('b-pay').checked = b.canPay;
    $('b-swap').checked = b.canSwap;
  }
  const byName = data.trustedNames.map((n) => `<tr><td>${esc(n.name)} <span class="tag tag-ok">ENS</span></td>
    <td>${n.address === ZERO ? '<span class="tag tag-warn">does not resolve: payments to it are held</span>' : `<span class="addr" title="${n.address}">${n.address}</span>`}</td>
    <td><button class="btn btn-small" data-untrust-name="${esc(n.name)}">Remove</button></td></tr>`);
  const byAddress = data.trusted.map((a) => `<tr><td>${esc(book[a.toLowerCase()] ?? 'No name')}</td>
    <td><span class="addr" title="${a}">${a}</span></td><td><button class="btn btn-small" data-untrust="${a}">Remove</button></td></tr>`);
  $('trusted-body').innerHTML = byName.length + byAddress.length ? [...byName, ...byAddress].join('')
    : '<tr class="empty"><td colspan="3">No one is trusted yet. Payments to trusted addresses settle at once; everyone else is held.</td></tr>';
}

function renderPending() {
  const list = keys ? pendingList() : [];
  $('pending-body').innerHTML = list.length ? list.map((p) => {
    const ready = p.readyAt <= now();
    return `<tr><td>${esc(p.label)}</td><td><span class="countdown" data-ends="${p.readyAt}">${ready ? 'ready' : countdown(p.readyAt)}</span></td>
      <td><button class="btn btn-small ${ready ? 'btn-primary' : ''}" data-apply="${p.id}" ${ready ? '' : 'disabled'}>Apply</button></td></tr>`;
  }).join('') : '<tr class="empty"><td colspan="3">Nothing waiting.</td></tr>';
}

function renderActivity() {
  const list = activity();
  $('activity-body').innerHTML = list.length ? list.map((a) => `<tr><td>${esc(new Date(a.time).toLocaleTimeString())}</td><td>${esc(a.label)}</td>
    <td>${a.ok ? '<span class="tag tag-ok">done</span>' : `<span class="tag tag-warn">${esc(a.reason ?? 'reverted')}</span>`}</td>
    <td>${a.hash ? `<a href="${EXPLORER}/tx/${a.hash}" target="_blank" rel="noopener">${short(a.hash)}</a>` : ''}</td></tr>`).join('')
    : '<tr class="empty"><td colspan="4">Every action you take here is listed, with its transaction on the explorer.</td></tr>';
}

setInterval(() => {
  document.querySelectorAll('.countdown[data-ends]').forEach((el) => {
    const left = Number(el.dataset.ends) - now();
    el.textContent = left > 0 ? countdown(Number(el.dataset.ends)) : 'ready';
    el.classList.toggle('is-soon', left > 0 && left < 60);
  });
}, 1000);

// ---------------------------------------------------------------- actions

document.addEventListener('click', async (e) => {
  const b = e.target.closest('button, .tabs a');
  if (!b) return;
  const owner = keys?.owner.address;
  if (b.dataset.view) {
    e.preventDefault();
    view = b.dataset.view;
    history.replaceState(null, '', `#review?view=${view}`);
    if (data) renderReview();
  } else if (b.dataset.cancel) {
    const [k, id] = b.dataset.cancel.split(':');
    await busy(b, () => send(`Cancel payment ${id}`, 'owner', tok(k).address, TOKEN, 'cancel', [BigInt(id)]));
  } else if (b.dataset.finish) {
    await busy(b, () => send(`Finish the ${tok(b.dataset.finish).symbol} unwrap`, 'owner', tok(b.dataset.finish).address, TOKEN, 'finishUnwrap', []));
  } else if (b.dataset.cancelUnwrap) {
    const t = tok(b.dataset.cancelUnwrap);
    await busy(b, () => send(`Watcher cancels the ${t.symbol} unwrap`, 'watcher', t.address, TOKEN, 'cancelUnwrap', [owner]));
  } else if (b.dataset.untrust) {
    await busy(b, () => policyChange(`Remove ${nameOf(b.dataset.untrust) ?? short(b.dataset.untrust)} from the trusted list`, 'setTrusted', [owner, b.dataset.untrust, false]));
  } else if (b.dataset.untrustName) {
    await busy(b, () => policyChange(`Remove ${b.dataset.untrustName} from the trusted list`, 'setTrustedName', [owner, b.dataset.untrustName, false]));
  } else if (b.dataset.apply) {
    const p = pendingList().find((x) => x.id === b.dataset.apply);
    await busy(b, async () => {
      const r = await send(`Apply: ${p.label}`, 'owner', D.registry, REGISTRY, 'execute', [BigInt(p.id), p.change]);
      if (r.ok) { savePending(pendingList().filter((x) => x.id !== p.id)); renderPending(); }
    });
  } else if (b.dataset.act === 'add-agent') {
    await busy(b, () => registryChange('Add the agent key', 'addAgentKey', [owner, keys.agent.address]));
  } else if (b.dataset.act?.startsWith('top-')) {
    const to = keys[b.dataset.act.slice(4)].address;
    await busy(b, async () => {
      status('Sending gas');
      try {
        const hash = await wallets.owner.sendTransaction({ to, value: parseEther('0.001') });
        const r = await client.waitForTransactionReceipt({ hash });
        record({ time: Date.now(), label: `Send 0.001 ETH to ${nameOf(to)}`, ok: r.status === 'success', hash });
        await refresh(r.blockNumber);
      } catch (err) { status(reason(err), true); }
    });
  }
});

$('register').addEventListener('click', (e) => busy(e.currentTarget, async () => {
  const owner = keys.owner.address;
  const pub = keys.passkey.publicKey; // 0x04 || x || y
  const r = await send('Register the owner', 'owner', D.registry, REGISTRY, 'register',
    [{ x: BigInt(`0x${pub.slice(4, 68)}`), y: BigInt(`0x${pub.slice(68)}`) }, [keys.rule0.address, keys.rule1.address, keys.rule2.address]]);
  if (!r.ok) return;
  const change = encodeAbiParameters([{ type: 'address' }, { type: 'bytes' }], [D.registry, changeOf(REGISTRY, 'appointWatcher', [owner, keys.watcher.address])]);
  const sigs = await quorum(await client.readContract({ address: D.registry, abi: REGISTRY, functionName: 'changeDigest', args: [owner, change] }));
  await send('Appoint the watcher', 'owner', D.registry, REGISTRY, 'appointWatcher', [owner, keys.watcher.address, sigs]);
}));

$('wrap-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const t = tok($('wrap-token').value);
    const amount = parseUnits($('wrap-amount').value, t.decimals);
    if (t.key === 'eth') return send(`Wrap ${fmt(t, amount)}`, 'owner', t.address, TOKEN, 'wrap', [amount], amount);
    const ok = await send('Allow the USDC vault to take the USDC', 'owner', D.usdc, ERC20, 'approve', [D.usdcVault, amount]);
    if (ok.ok) await send(`Wrap ${fmt(t, amount)}`, 'owner', t.address, TOKEN, 'wrap', [amount]);
  });
});

$('unwrap-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const owner = keys.owner.address;
    const t = tok($('unwrap-token').value);
    const amount = parseUnits($('unwrap-amount').value, t.decimals);
    if (!(await approve(`Unwrap <strong>${fmt(t, amount)}</strong> to your own wallet`, [['From', who(owner)], ['Delay', 'twelve hours, then you finish it']]))) return status('Declined');
    const n = nonce(), deadline = BigInt(now() + 3600);
    const digest = await client.readContract({ address: t.address, abi: TOKEN, functionName: 'unwrapApprovalDigest', args: [{ owner, token: t.address, amount, nonce: n, deadline }] });
    const sig = await keys.passkey.sign({ hash: digest });
    await send(`Request an unwrap of ${fmt(t, amount)}`, 'owner', t.address, TOKEN, 'requestUnwrap', [amount, n, deadline, sig]);
  });
});

$('send-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const owner = keys.owner.address;
    let to;
    try { to = await lookup($('send-to').value); } catch (err) { return status(err.message, true); }
    const t = tok($('send-token').value);
    const amount = parseUnits($('send-amount').value, t.decimals);
    const [trusted, takes] = await Promise.all([
      client.readContract({ address: D.policy, abi: POLICY, functionName: 'isTrusted', args: [owner, to] }),
      preference(to, t),
    ]);
    const name = nameOf(to);
    const ok = await approve(
      `Pay <strong>${name ? esc(name) : 'an address with no name'}</strong> <strong>${fmt(t, amount)}</strong>`,
      [['To', `<span class="mono">${to}</span>`], ['Trusted', trusted ? `yes: it settles at once${ens[to.toLowerCase()] ? ', by its ENS name, resolved just now' : ''}` : '<span class="tag tag-held">no: it will be held</span>'], ['Takes it (ENSIP-31)', takes], ['From', who(owner)]],
    );
    if (!ok) return status('Declined');
    const n = nonce(), deadline = BigInt(now() + 3600);
    const digest = await client.readContract({ address: t.address, abi: TOKEN, functionName: 'passkeyApprovalDigest', args: [{ owner, token: t.address, recipient: to, amount, nonce: n, deadline }] });
    const sig = await keys.passkey.sign({ hash: digest });
    await send(`Pay ${name ?? short(to)} ${fmt(t, amount)}`, 'owner', t.address, TOKEN, 'payApproved', [to, amount, n, deadline, sig]);
  });
});

$('since-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const since = BigInt(Math.floor(new Date($('since-input').value).getTime() / 1000));
    for (const k of ['eth', 'usdc']) {
      if (data.payments.some((p) => p.t.key === k && p.status === 1)) {
        await send(`Cancel every ${tok(k).symbol} payment since ${new Date(Number(since) * 1000).toLocaleString()}`, 'owner', tok(k).address, TOKEN, 'cancelSince', [keys.owner.address, since]);
      }
    }
  });
});

$('clear-review').addEventListener('click', (e) => busy(e.currentTarget, async () => {
  const owner = keys.owner.address, agent = keys.agent.address;
  const total = data.discretionary.reduce((s, x) => s + x.value, 0n);
  if (!(await approve(`Clear the review: <strong>${data.discretionary.length}</strong> payments, <strong>${usd(total)}</strong>`, [['Effect', 'refills your agent\'s discretionary amount']]))) return status('Declined');
  const change = toFunctionSelector(fn(POLICY, 'clearReview')) + encodeAbiParameters([{ type: 'address' }, { type: 'address' }], [owner, agent]).slice(2);
  const digest = await client.readContract({ address: D.policy, abi: POLICY, functionName: 'changeDigest', args: [owner, change] });
  await send('Clear the review', 'owner', D.policy, POLICY, 'clearReview', [owner, agent, await keys.passkey.sign({ hash: digest })]);
}));

$('budget-form').addEventListener('input', () => ($('budget-form').dataset.touched = '1'));
$('budget-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const owner = keys.owner.address;
    const old = data.budget;
    const until = BigInt(Math.floor(new Date(`${$('b-until').value}T23:59:59`).getTime() / 1000));
    // Keeping the old expiry when the date is unchanged keeps a tightening a tightening.
    const expiry = old.expiry > 0n && new Date(Number(old.expiry) * 1000).toISOString().slice(0, 10) === $('b-until').value ? old.expiry : until;
    const budget = {
      perWindow: parseUnits($('b-amount').value, 6), window: BigInt($('b-window').value), perPaymentCap: old.perPaymentCap,
      expiry, canPay: $('b-pay').checked, canSwap: $('b-swap').checked, discretionary: parseUnits($('b-disc').value || '0', 6), refillOnReview: true,
    };
    const r = await policyChange(`Budget: $${$('b-amount').value} a ${$('b-window').selectedOptions[0].text}`, 'setBudget', [owner, keys.agent.address, budget]);
    if (r.ok) delete $('budget-form').dataset.touched;
  });
});

$('trust-form').addEventListener('submit', (e) => {
  e.preventDefault();
  busy(e.submitter, async () => {
    const name = $('trust-name').value.trim();
    const input = $('trust-addr').value.trim();
    // An ENS name is trusted as a name: the policy resolves it on every payment, so the entry follows the name.
    if (isEnsName(input)) {
      try { await lookup(input); } catch (err) { return status(err.message, true); }
      return policyChange(`Trust ${input.toLowerCase()}`, 'setTrustedName', [keys.owner.address, input.toLowerCase(), true]);
    }
    let address;
    try { address = resolve(input); } catch (err) { return status(err.message, true); }
    if (name) saveName(address, name);
    await policyChange(`Trust ${name || short(address)}`, 'setTrusted', [keys.owner.address, address, true]);
  });
});

// ---------------------------------------------------------------- start

function start(secret) {
  loadKeys(secret);
  $('keys-empty').hidden = true;
  $('keys-full').hidden = false;
  renderActivity();
  renderPending();
  refresh();
}

$('seed-form').addEventListener('submit', (e) => {
  e.preventDefault();
  const v = $('seed-input').value.trim();
  if (!/^0x[0-9a-fA-F]{1,64}$/.test(v)) return status('The secret is a 0x… hex number, like the PRIVATE_KEY in local.env', true);
  localStorage.setItem(STORE + 'seed', v);
  start(v);
});
$('seed-new').addEventListener('click', () => {
  const v = keccak256(crypto.getRandomValues(new Uint8Array(32)));
  localStorage.setItem(STORE + 'seed', v);
  start(v);
});
$('seed-forget').addEventListener('click', () => {
  localStorage.removeItem(STORE + 'seed');
  location.reload();
});

async function boot() {
  D = await fetch('deployments/11155111.json').then((r) => (r.ok ? r.json() : Promise.reject()))
    .catch(() => fetch('../deployments/11155111.json').then((r) => r.json()));
  // The demo actors' ENS names, from script/ens.sh. Optional: without it the page shows the names kept here.
  const E = await fetch('deployments/11155111-ens.json').then((r) => (r.ok ? r.json() : Promise.reject()))
    .catch(() => fetch('../deployments/11155111-ens.json').then((r) => (r.ok ? r.json() : null))).catch(() => null);
  if (E) ensBook = Object.fromEntries(Object.entries(E.names).map(([n, a]) => [a.toLowerCase(), n]));
  if (E?.records) RECORDS = E.records;
  const secret = localStorage.getItem(STORE + 'seed');
  if (secret) start(secret);
  else {
    for (const id of ['review-body', 'balances-body', 'trusted-body']) $(id).innerHTML = '<tr class="empty"><td colspan="6">Choose the keys first, above.</td></tr>';
    renderPending();
  }
  setInterval(() => refresh(), 15000);
}
boot();
