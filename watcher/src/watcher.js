// The Boomerang watcher: listens for held payments and pending unwraps from the owners it watches, and cancels what
// breaks the rule before the hold ends. Its key can only cancel (invariant 19).
//
//   RPC_URL=... WATCHER_KEY=0x... OWNERS=0xabc,0xdef node src/watcher.js
//
// Optional: DEPLOYMENT (default ../deployments/11155111.json), STATE_FILE (default state.json), FROM_BLOCK,
// BATCH_AT (3), POLL_MS (6000), MIN_GAS_ETH (0.002), ALLOW_UNWRAPS (owners whose unwraps are expected),
// CONFIRMATIONS (2), ONCE (check up to the head once and exit, for a scheduled run).
//
// Guardian mode (GUARDIAN=1, for Hedera): instead of cancelling every held payment to an untrusted receiver, a floor
// of hard limits cancels what breaks them and the guardian agent decides the rest (src/guardian.js, src/model.js).
// GUARDIAN_CAPS (bUsdc:100,bEth:0.05, whole tokens; a twentieth of the cap seeds the warm-up history's usual amount), GUARDIAN_BURST (3 payments to a new receiver an hour),
// GUARDIAN_THRESHOLD (0.5, used when there is no model), WARMUP_RECEIVERS (regular sellers for the synthetic history),
// HCS_TOPIC and HEDERA_KEY (log each decision to the Hedera Consensus Service).
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { createPublicClient, createWalletClient, defineChain, http, parseAbi, parseEther, formatEther, BaseError } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { CALLS, RULE, flag, plan, unwrapAction } from './rule.js';
import { decide, features, profile, score, warmup } from './guardian.js';
import { ask } from './model.js';
import { record } from './hcs.js';

const TOKEN_ABI = parseAbi([
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
  'event PaymentSettled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount)',
  'function decimals() view returns (uint8)',
  'event UnwrapRequested(address indexed account, uint256 amount, uint64 readyAt)',
  'function statusOf(uint256 id) view returns (uint8)',
  'function pendingUnwrapOf(address account) view returns ((uint256 amount, uint64 readyAt))',
  'function cancel(uint256 id)',
  'function cancelTo(address sender, address receiver)',
  'function cancelUnwrap(address account)',
  'error AlreadyCancelled()',
  'error HoldEnded()',
  'error NotOwnerOrWatcher()',
  'error NotRuleKeyOrWatcher()',
  'error NoUnwrapPending()',
  'error UnknownPayment()',
]);
const POLICY_ABI = parseAbi(['function isTrusted(address owner, address account) view returns (bool)']);
const REGISTRY_ABI = parseAbi(['function isWatcher(address owner, address watcher) view returns (bool)']);
const HELD = 1;
const CATCH_UP_BLOCKS = 7200n; // about a day of Sepolia blocks, longer than the 12-hour default hold
const CHUNK = 2000n;

const env = (k, d) => process.env[k] ?? d;
const need = (k) => env(k) ?? (console.error(`set ${k}`), process.exit(1));
const log = (event, data) => console.log(JSON.stringify({ time: new Date().toISOString(), event, ...data }, big));
const big = (_, v) => (typeof v === 'bigint' ? v.toString() : v);

const deployment = JSON.parse(readFileSync(env('DEPLOYMENT', new URL('../../deployments/11155111.json', import.meta.url)), 'utf8'));
const tokens = [deployment.bEth, deployment.bUsdc].filter(Boolean);
const owners = need('OWNERS').split(',').map((a) => a.trim());
const allowUnwraps = new Set(env('ALLOW_UNWRAPS', '').split(',').filter(Boolean).map((a) => a.trim().toLowerCase()));
const batchAt = Number(env('BATCH_AT', 3));
const pollMs = Number(env('POLL_MS', 6000));
const minGas = parseEther(env('MIN_GAS_ETH', '0.002'));
const confirmations = BigInt(env('CONFIRMATIONS', 2));
const stateFile = env('STATE_FILE', 'state.json');

const account = privateKeyToAccount(need('WATCHER_KEY'));
const rpc = need('RPC_URL');
const chainId = await createPublicClient({ transport: http(rpc) }).getChainId();
const chain = defineChain({ id: chainId, name: `chain ${chainId}`, nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
const client = createPublicClient({ chain, transport: http(rpc) });
const wallet = createWalletClient({ account, chain, transport: http(rpc) });

const read = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args });

// ---------------------------------------------------------------- guardian mode

const guardian = Boolean(env('GUARDIAN'));
const caps = Object.fromEntries(env('GUARDIAN_CAPS', 'bUsdc:100,bEth:0.05').split(',').map((kv) => {
  const [k, v] = kv.split(':');
  return [deployment[k].toLowerCase(), Number(v)];
}));
const burst = Number(env('GUARDIAN_BURST', 3));
const threshold = Number(env('GUARDIAN_THRESHOLD', 0.5));
const warmupReceivers = env('WARMUP_RECEIVERS', '').split(',').filter(Boolean);
/** Every payment the watched owners made, settled or held, per token: what the guardian learns from. */
// ponytail: in memory, rebuilt from the blocks scanned since start; persist it with the state file if restarts lose
// too much.
const history = new Map();
const decimals = new Map();
const blockTimes = new Map();

const timeOf = async (blockNumber) => {
  if (!blockTimes.has(blockNumber)) blockTimes.set(blockNumber, Number((await client.getBlock({ blockNumber })).timestamp));
  return blockTimes.get(blockNumber);
};
const whole = async (token, amount) => {
  if (!decimals.has(token)) decimals.set(token, Number(await read(token, TOKEN_ABI, 'decimals')));
  return Number(amount) / 10 ** decimals.get(token);
};

async function remember(logs) {
  for (const l of logs) {
    const key = `${l.address}|${l.args.sender}`.toLowerCase();
    if (!history.has(key)) history.set(key, []);
    history.get(key).push({ id: l.args.id, receiver: l.args.receiver, amount: await whole(l.address, l.args.amount), time: await timeOf(l.blockNumber) });
  }
}

/** The guardian's decision for one held payment, logged on-chain to HCS and here. */
async function judge(p, time) {
  const token = p.token.toLowerCase();
  const past = (history.get(`${token}|${p.sender}`.toLowerCase()) ?? []).filter((h) => h.id !== p.id && h.time <= time);
  // Until there is real history, a synthetic week of small payments to the regular sellers warms the profile up.
  // ponytail: the usual amount is taken as a twentieth of the owner's cap; a per-token setting if that misleads.
  const usual = Number.isFinite(caps[token]) ? caps[token] / 20 : 1;
  const learned = past.length >= 10 ? past : [...warmup(warmupReceivers.length ? warmupReceivers : [p.sender], time, usual), ...past];
  const prof = profile(learned);
  const recent = past.filter((h) => h.time > time - 3600);
  const f = features({ receiver: p.receiver, amount: await whole(p.token, p.amount), time }, prof, recent);
  const s = score(f);
  const limits = { maxAmount: caps[token] ?? Infinity, maxToNewReceiverPerHour: burst };
  const model = (f.amount > limits.maxAmount) ? null : await ask(f, s); // the floor decides those without the model
  const d = decide(f, limits, threshold, model);
  const entry = { token: p.token, id: p.id, sender: p.sender, receiver: p.receiver, amount: f.amount, score: s.score, ...d, model: model?.model ?? null, features: f };
  entry.hcs = await record(entry);
  log('guardian', entry);
  return d;
}


/** Sends one cancel, after simulating it. A cancel another watcher already sent, or one the contract refuses (a
 * payment the owner approved with the passkey), is logged and skipped. */
async function send(action) {
  if (!CALLS.includes(action.call)) throw new Error(`refusing ${action.call}: a watcher only cancels`);
  const base = { token: action.token, call: action.call, ids: action.ids, receiver: action.receiver, rule: action.rule ?? RULE };
  try {
    const { request } = await client.simulateContract({
      account, address: action.token, abi: TOKEN_ABI, functionName: action.call, args: action.args,
    });
    const hash = await wallet.writeContract(request);
    const receipt = await client.waitForTransactionReceipt({ hash });
    log(receipt.status === 'success' ? 'cancelled' : 'cancel-failed', { ...base, tx: hash });
  } catch (e) {
    const reason = e instanceof BaseError ? (e.walk((x) => x.data?.errorName)?.data?.errorName ?? e.shortMessage) : String(e);
    log('skipped', { ...base, reason });
  }
}

async function checkHeld(logs) {
  const block = await client.getBlock();
  const payments = await Promise.all(logs.map(async (l) => ({
    id: l.args.id, token: l.address, sender: l.args.sender, receiver: l.args.receiver, endsAt: l.args.endsAt,
    held: Number(await read(l.address, TOKEN_ABI, 'statusOf', [l.args.id])) === HELD,
    trusted: await read(deployment.policy, POLICY_ABI, 'isTrusted', [l.args.sender, l.args.receiver]),
    amount: l.args.amount, time: await timeOf(l.blockNumber),
  })));
  for (const p of payments.filter((p) => p.held && !p.trusted && p.endsAt <= block.timestamp)) {
    log('too-late', { token: p.token, ids: [p.id], receiver: p.receiver, rule: RULE }); // its hold already ended
  }
  if (!guardian) {
    for (const action of plan(flag(payments, block.timestamp), batchAt)) await send(action);
    return;
  }
  for (const p of flag(payments, block.timestamp)) {
    const d = await judge(p, p.time);
    if (d.action === 'cancel') await send({ call: 'cancel', token: p.token, args: [p.id], ids: [p.id], receiver: p.receiver, rule: `guardian (${d.by}): ${d.reason}` });
  }
}

async function checkUnwraps(logs) {
  for (const l of logs) {
    const pending = (await read(l.address, TOKEN_ABI, 'pendingUnwrapOf', [l.args.account])).amount > 0n;
    const action = unwrapAction({ token: l.address, account: l.args.account, pending }, allowUnwraps);
    if (action) await send({ ...action, rule: 'unwrap not expected by the owner' });
    else if (pending) log('unwrap-allowed', { token: l.address, account: l.args.account });
  }
}

let lowGasWarned = false;
async function checkGas() {
  const balance = await client.getBalance({ address: account.address });
  if (balance < minGas && !lowGasWarned) console.warn(`watcher gas low: ${formatEther(balance)} ETH left at ${account.address}`);
  lowGasWarned = balance < minGas;
}

async function main() {
  log('start', { watcher: account.address, owners, tokens, batchAt, guardian });
  for (const owner of owners) {
    if (!(await read(deployment.registry, REGISTRY_ABI, 'isWatcher', [owner, account.address]))) {
      console.warn(`not an appointed watcher for ${owner}: its cancels will fail`);
    }
  }
  const head = await client.getBlockNumber();
  const saved = existsSync(stateFile) ? BigInt(JSON.parse(readFileSync(stateFile, 'utf8')).lastBlock) : null;
  let from = saved !== null ? saved + 1n : BigInt(env('FROM_BLOCK', head > CATCH_UP_BLOCKS ? head - CATCH_UP_BLOCKS : 0n));
  log('catch-up', { from });

  for (;;) {
    try {
      await checkGas();
      // A few blocks behind the head, so a lagging RPC server has seen every block it is asked about.
      const to = (await client.getBlockNumber()) - confirmations;
      while (from <= to) {
        const end = from + CHUNK - 1n < to ? from + CHUNK - 1n : to;
        const range = { address: tokens, fromBlock: from, toBlock: end };
        const [held, unwraps, settled] = await Promise.all([
          client.getContractEvents({ ...range, abi: TOKEN_ABI, eventName: 'PaymentHeld', args: { sender: owners } }),
          client.getContractEvents({ ...range, abi: TOKEN_ABI, eventName: 'UnwrapRequested', args: { account: owners } }),
          guardian ? client.getContractEvents({ ...range, abi: TOKEN_ABI, eventName: 'PaymentSettled', args: { sender: owners } }) : [],
        ]);
        if (guardian) await remember([...settled, ...held]);
        if (held.length) await checkHeld(held);
        if (unwraps.length) await checkUnwraps(unwraps);
        writeFileSync(stateFile, JSON.stringify({ lastBlock: end.toString() }));
        from = end + 1n;
      }
    } catch (e) {
      console.error('poll failed, retrying:', e.shortMessage ?? e.message);
      if (env('ONCE')) process.exit(1);
    }
    if (env('ONCE')) return;
    await new Promise((r) => setTimeout(r, pollMs));
  }
}

main();
