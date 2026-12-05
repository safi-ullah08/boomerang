// The Boomerang watcher: listens for held payments and pending unwraps from the owners it watches, and cancels what
// breaks the rule before the hold ends. Its key can only cancel (invariant 19).
//
//   RPC_URL=... WATCHER_KEY=0x... OWNERS=0xabc,0xdef node src/watcher.js
//
// Optional: DEPLOYMENT (default ../deployments/11155111.json), STATE_FILE (default state.json), FROM_BLOCK,
// BATCH_AT (3), POLL_MS (6000), MIN_GAS_ETH (0.002), ALLOW_UNWRAPS (owners whose unwraps are expected),
// CONFIRMATIONS (2), ONCE (check up to the head once and exit, for a scheduled run).
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { createPublicClient, createWalletClient, defineChain, http, parseAbi, parseEther, formatEther, BaseError } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { CALLS, RULE, flag, plan, unwrapAction } from './rule.js';

const TOKEN_ABI = parseAbi([
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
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
const tokens = [deployment.bEth, deployment.bUsdc];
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
  })));
  for (const p of payments.filter((p) => p.held && !p.trusted && p.endsAt <= block.timestamp)) {
    log('too-late', { token: p.token, ids: [p.id], receiver: p.receiver, rule: RULE }); // its hold already ended
  }
  for (const action of plan(flag(payments, block.timestamp), batchAt)) await send(action);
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
  log('start', { watcher: account.address, owners, tokens, batchAt });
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
        const [held, unwraps] = await Promise.all([
          client.getContractEvents({ ...range, abi: TOKEN_ABI, eventName: 'PaymentHeld', args: { sender: owners } }),
          client.getContractEvents({ ...range, abi: TOKEN_ABI, eventName: 'UnwrapRequested', args: { account: owners } }),
        ]);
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
