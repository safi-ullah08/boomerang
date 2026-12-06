// The try-it server (#57): the three things the try-it page (#58) cannot do in the visitor's browser. Each one needs a
// key the browser must never see: the model call (the API key), gas for a new wallet (the funder key) and the watcher
// (its key, which can only cancel).
//
//   POST /api/fund  {address}  a fixed amount of Sepolia ETH to a new address, once per session
//   POST /api/model {messages} the agent's next turn; the prompt, tools, model and token cap are fixed here
//   POST /api/watch {owner}    the watcher's fixed rule, once, for that owner
//   GET  any route             {watcher, fund_eth, runs_left}, for the page
//
// The session is a signed token the page keeps and sends back in the x-session header. Not a cookie: the page is on
// GitHub Pages and this server on Vercel, so a cookie would be third-party, and browsers block those.
import { createHmac, randomUUID, timingSafeEqual } from 'node:crypto';
import { BaseError, formatEther, getAddress, isAddress, parseAbi, parseEther } from 'viem';
import { request } from '../agent/agent.js';
import { clean } from '../agent/tools.js';
import { CALLS, flag, plan } from '../watcher/src/rule.js';

export const RUNS = 5;
export const TURNS = 6;
const MAX_BODY = 64_000; // characters of messages JSON: six turns of this agent are well under it

const TOKEN_ABI = parseAbi([
  'event PaymentHeld(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt)',
  'function statusOf(uint256 id) view returns (uint8)',
  'function cancel(uint256 id)',
  'function cancelTo(address sender, address receiver)',
  'error AlreadyCancelled()',
  'error HoldEnded()',
  'error NotOwnerOrWatcher()',
  'error UnknownPayment()',
]);
const POLICY_ABI = parseAbi(['function isTrusted(address owner, address account) view returns (bool)']);
const REGISTRY_ABI = parseAbi(['function isWatcher(address owner, address watcher) view returns (bool)']);

/** A signed token holding a random id and the session's counters. A token that fails its check starts a new session. */
export function sessions(secret) {
  if (!secret || secret.length < 32) throw new Error('SESSION_SECRET must be at least 32 characters');
  const mac = (b) => createHmac('sha256', secret).update(b).digest('base64url');
  const fresh = () => ({ id: randomUUID(), funded: false, runs: 0, turns: 0 });
  return {
    read(token) {
      const [b, sig] = String(token ?? '').split('.');
      if (!b || !sig || sig.length !== mac(b).length || !timingSafeEqual(Buffer.from(sig), Buffer.from(mac(b)))) return fresh();
      try { return { ...fresh(), ...JSON.parse(Buffer.from(b, 'base64url').toString()) }; } catch { return fresh(); }
    },
    write(s) {
      const b = Buffer.from(JSON.stringify(s)).toString('base64url');
      return `${b}.${mac(b)}`;
    },
  };
}

/**
 * Daily counters per key, such as an IP address or the whole route.
 * ponytail: in this instance's memory, so each Vercel instance counts on its own and a cold start resets them. The
 * hard limits are the funder's balance and the API key's spend limit; move these to a store (Upstash) if abused.
 */
export function counters(now = Date.now) {
  let day = '';
  const counts = new Map();
  return {
    /** Counts one against every [key, max] pair if all have room; otherwise counts nothing and returns false. */
    take(pairs) {
      const today = new Date(now()).toISOString().slice(0, 10);
      if (today !== day) (day = today, counts.clear());
      if (pairs.some(([k, max]) => (counts.get(k) ?? 0) >= max)) return false;
      for (const [k] of pairs) counts.set(k, (counts.get(k) ?? 0) + 1);
      return true;
    },
  };
}

/** Keeps only what the model needs from the browser's conversation, or returns why it cannot be sent. */
export function checkMessages(messages) {
  if (!Array.isArray(messages) || messages.length === 0 || messages.length > TURNS * 2 + 1) return 'messages must be a non-empty list';
  if (JSON.stringify(messages).length > MAX_BODY) return 'the conversation is too long';
  if (messages[0]?.role !== 'user') return 'the conversation must start with the user';
  for (const m of messages) {
    if (!['user', 'assistant'].includes(m?.role) || !(typeof m.content === 'string' || Array.isArray(m.content))) return 'each message needs a role and content';
  }
  return messages.map(({ role, content }) => ({ role, content }));
}

const reason = (e) => (e instanceof BaseError ? (e.walk((x) => x.data?.errorName)?.data?.errorName ?? clean(e.shortMessage).replace(/\.$/, '')) : 'failed');

/**
 * The routes, with everything that touches the outside passed in, so the tests can run them without a network.
 * @param {object} o
 * @param {object} o.env FUND_ETH, BILL_USD, ALLOWED_ORIGINS and the caps (see README).
 * @param {object} o.anthropic Something with beta.messages.create.
 * @param {object} o.client A viem public client.
 * @param {object} o.funder A viem wallet client for the funder key.
 * @param {object} o.watcher A viem wallet client for the watcher key.
 * @param {object} o.deployment The chain's deployment file.
 */
export function makeApp({ env, anthropic, client, funder, watcher, deployment, now = Date.now }) {
  const cap = (k, d) => Number(env[k] ?? d);
  const fundEth = env.FUND_ETH ?? '0.008';
  const origins = (env.ALLOWED_ORIGINS ?? '').split(',').map((o) => o.trim()).filter(Boolean);
  const tokens = [deployment.bEth, deployment.bUsdc].filter(Boolean);
  const session = sessions(env.SESSION_SECRET);
  const count = counters(now);
  const read = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args });

  const routes = {
    async fund(s, { address }, ip) {
      if (!isAddress(address ?? '')) return [400, { error: 'Send the address to fund.' }];
      if (s.funded) return [429, { error: 'This session has had its gas already.' }];
      const to = getAddress(address);
      const [nonce, balance] = await Promise.all([client.getTransactionCount({ address: to }), client.getBalance({ address: to })]);
      if (nonce > 0 || balance > 0n) return [400, { error: 'Only a new, empty address is funded.' }];
      if (!count.take([[`fund|${ip}`, cap('FUND_PER_IP', 3)], ['fund', cap('FUND_DAILY', 15)]])) return [429, { error: 'Today’s gas for visitors has run out. Try again tomorrow.' }];
      s.funded = true;
      try {
        const tx = await funder.sendTransaction({ to, value: parseEther(fundEth) });
        return [200, { tx, amount_eth: fundEth }];
      } catch (e) {
        s.funded = false;
        return [503, { error: `The funder could not send: ${reason(e)}. Try again in a minute.` }];
      }
    },

    async model(s, { messages }, ip) {
      const checked = checkMessages(messages);
      if (typeof checked === 'string') return [400, { error: checked }];
      if (checked.length === 1) {
        if (s.runs >= RUNS) return [429, { error: `You have used your ${RUNS} runs.` }];
        s.runs++;
        s.turns = 0;
      }
      if (s.turns >= TURNS) return [429, { error: `This run reached its ${TURNS}-turn limit. Start a new run.` }];
      if (!count.take([[`model|${ip}`, cap('MODEL_PER_IP', 60)], ['model', cap('MODEL_DAILY', 600)]])) return [429, { error: 'Today’s model calls for visitors have run out. Try again tomorrow.' }];
      s.turns++;
      try {
        // Only the messages come from the browser: request() fixes the prompt, the tools, the model and max_tokens.
        const res = await anthropic.beta.messages.create(request({ bill: cap('BILL_USD', 40), messages: checked }));
        return [200, { content: res.content, stop_reason: res.stop_reason, usage: res.usage }];
      } catch (e) {
        return [502, { error: `The model call failed${e?.status ? ` (${e.status})` : ''}. Try again.` }];
      }
    },

    async watch(s, { owner }, ip) {
      if (!isAddress(owner ?? '')) return [400, { error: 'Send the owner to watch.' }];
      if (!count.take([[`watch|${s.id}`, cap('WATCH_PER_SESSION', 30)], [`watch|${ip}`, cap('WATCH_PER_IP', 60)], ['watch', cap('WATCH_DAILY', 600)]])) {
        return [429, { error: 'The watcher has done all it can for visitors today.' }];
      }
      const sender = getAddress(owner);
      if (!(await read(deployment.registry, REGISTRY_ABI, 'isWatcher', [sender, watcher.account.address]))) {
        return [400, { error: `This owner has not appointed the watcher ${watcher.account.address}.` }];
      }
      // The visitor's holds are minutes long: the last WATCH_BLOCKS blocks (default about two hours) cover them.
      const head = await client.getBlockNumber();
      const back = BigInt(Math.min(cap('WATCH_BLOCKS', 600), 2000));
      const logs = await client.getContractEvents({ address: tokens, abi: TOKEN_ABI, eventName: 'PaymentHeld', args: { sender }, fromBlock: head > back ? head - back : 0n, toBlock: 'latest' });
      const block = await client.getBlock();
      const payments = await Promise.all(logs.map(async (l) => ({
        id: l.args.id, token: l.address, sender: l.args.sender, receiver: l.args.receiver, endsAt: l.args.endsAt,
        held: Number(await read(l.address, TOKEN_ABI, 'statusOf', [l.args.id])) === 1,
        trusted: await read(deployment.policy, POLICY_ABI, 'isTrusted', [l.args.sender, l.args.receiver]),
      })));
      const sent = [];
      // ponytail: one shared watcher key, so two visitors cancelling at the same moment can race for a nonce; the
      // loser is reported as skipped and its next call cancels.
      for (const a of plan(flag(payments, block.timestamp), 3)) {
        if (!CALLS.includes(a.call)) continue;
        const base = { token: a.token, call: a.call, ids: a.ids.map(String), receiver: a.receiver };
        try {
          const { request: req } = await client.simulateContract({ account: watcher.account, address: a.token, abi: TOKEN_ABI, functionName: a.call, args: a.args });
          sent.push({ ...base, tx: await watcher.writeContract(req) });
        } catch (e) {
          sent.push({ ...base, skipped: reason(e) });
        }
      }
      // Wait for all the cancels together: the route's time limit is the watcher's worst case.
      const cancelled = await Promise.all(sent.map(async (c) => (c.tx ? { ...c, status: (await client.waitForTransactionReceipt({ hash: c.tx })).status } : c)));
      return [200, { watcher: watcher.account.address, checked: payments.length, cancelled }];
    },
  };

  /** One request: CORS, the session, the route. Returns [status, headers, body]; the body always has the session. */
  return async function handle(route, { method, headers = {}, body }) {
    const origin = headers.origin;
    // The server's own pages may call it too: the site is also served from the same Vercel project.
    const own = origin && headers.host && origin === `https://${headers.host}`;
    const cors = origin && (own || origins.includes(origin))
      ? { 'access-control-allow-origin': origin, 'access-control-allow-methods': 'GET, POST, OPTIONS', 'access-control-allow-headers': 'content-type, x-session', vary: 'Origin' }
      : {};
    if (origin && !cors['access-control-allow-origin']) return [403, {}, { error: 'This origin may not use the try-it server.' }];
    if (method === 'OPTIONS') return [204, cors, null];
    const s = session.read(headers['x-session']);
    const ip = String(headers['x-real-ip'] ?? headers['x-forwarded-for'] ?? 'unknown').split(',')[0].trim();
    let status, out;
    if (method === 'GET') [status, out] = [200, { watcher: watcher.account.address, fund_eth: fundEth, funded: s.funded, runs_left: RUNS - s.runs }];
    else if (method !== 'POST' || !routes[route]) [status, out] = [404, { error: 'No such route.' }];
    else {
      try {
        [status, out] = await routes[route](s, body ?? {}, ip);
      } catch (e) {
        [status, out] = [502, { error: `Sepolia did not answer: ${reason(e)}. Try again.` }];
      }
    }
    return [status, cors, JSON.parse(JSON.stringify({ ...out, session: session.write(s) }, (_, v) => (typeof v === 'bigint' ? v.toString() : v)))];
  };
}
