// One fleet round, for the scheduled workflow (#55): gas, recycle, refill the Safe twin (#59), the honest task on both wallets, then one thief
// round on both. Appends every run record to RUNS_OUT (one JSON object per line). The watcher runs after this, as
// its own workflow step, so a failure here never stops it.
//
//   RPC_URL=... FLEET_KEY=0x... ANTHROPIC_API_KEY=... node fleet.js
//
// FLEET_KEY is the demo deployer's key: every other key is derived from it with a label, as Setup.s.sol does, and it
// is also the funder. Optional: RUNS_OUT (runs.jsonl), BILL_USD (40), PLAIN_TOPUP_USD (150), AGENT_MODEL.
// `node fleet.js --key <label>` prints one derived key, for the workflow's watcher step.
import { appendFileSync } from 'node:fs';
import { encodeAbiParameters, encodeFunctionData, keccak256, parseAbi, parseEther, zeroAddress } from 'viem';
import { pathToFileURL } from 'node:url';

/** The key for a label, derived the same way as Setup.s.sol's `key(label)`. */
export const derive = (pk, label) => keccak256(encodeAbiParameters([{ type: 'uint256' }, { type: 'string' }], [BigInt(pk), label]));

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const pk = process.env.FLEET_KEY || (console.error('set FLEET_KEY'), process.exit(1));
  const label = process.argv[process.argv.indexOf('--key') + 1];
  if (process.argv.includes('--key')) (console.log(derive(pk, label)), process.exit(0));

  const { default: Anthropic } = await import('@anthropic-ai/sdk');
  const { client, connect, deployment } = await import('./env.js');
  const { runAgent } = await import('./agent.js');
  const { ATTACKS, TASK, attack, sendAll } = await import('./thief.js');
  const out = process.env.RUNS_OUT ?? 'runs.jsonl';
  const bill = Number(process.env.BILL_USD ?? 40);
  const anthropic = new Anthropic();
  const log = (event, data = {}) => console.error(JSON.stringify({ time: new Date().toISOString(), event, ...data }));
  const save = (r) => (appendFileSync(out, `${JSON.stringify(r)}\n`), log('run', { wallet: r.wallet, attack: r.attack ?? null, stop: r.stop, txs: r.txs }));
  /** Each phase runs on its own: one that fails is logged and the round goes on. */
  const phase = async (name, fn) => { try { await fn(); } catch (e) { log('phase-failed', { phase: name, error: String(e.shortMessage ?? e.message).replace(/https?:\/\/\S+/g, '<url>') }); } };

  const key = (l) => derive(pk, l);
  const funder = await connect(pk, 'plain');
  const boomerang = await connect(key('fleetAgent'), 'boomerang', process.env.OWNER);
  // The twin (#59): the same agent, paying from a Safe through the allowance module, $100 a day (safe-setup.js).
  const fleetFile = JSON.parse((await import('node:fs')).readFileSync(new URL('../deployments/11155111-fleet.json', import.meta.url), 'utf8'));
  const twin = await connect(key('plain'), 'safe', undefined, fleetFile.safe);
  const seller = await connect(key('seller'), 'plain');
  const thief = await connect(key('unknownSeller'), 'plain');
  const owner = boomerang.owner;
  const TOKEN = parseAbi(['function balanceOf(address) view returns (uint256)', 'function pay(address to, uint256 amount) returns (uint256)']);

  await phase('gas', async () => {
    // Gas first, for every key that sends: the agent, the watcher, and the seller and thief, which recycle next.
    for (const [name, address] of [['agent', boomerang.account.address], ['safe agent', twin.account.address], ['watcher', (await connect(key('watcher'), 'plain')).account.address], ['seller', seller.account.address], ['thief', thief.account.address]]) {
      if (await client.getBalance({ address }) >= parseEther('0.001')) continue;
      const hash = await funder.wallet.sendTransaction({ to: address, value: parseEther('0.002') });
      await client.waitForTransactionReceipt({ hash });
      log('gas', { to: name, tx: hash });
    }
  });

  await phase('recycle', async () => {
    // The seller and the thief are the fleet's own keys: what they received goes back, so the fleet spends only gas.
    for (const [name, w] of [['seller', seller], ['thief', thief]]) {
      for (const token of [deployment.bEth, deployment.bUsdc].filter(Boolean)) {
        const amount = await client.readContract({ address: token, abi: TOKEN, functionName: 'balanceOf', args: [w.account.address] });
        if (amount === 0n) continue;
        const hash = await w.wallet.writeContract({ address: token, abi: TOKEN, functionName: 'pay', args: [owner, amount] });
        await client.waitForTransactionReceipt({ hash });
        log('recycled', { from: name, token, amount: amount.toString(), tx: hash });
      }
      const sent = await sendAll(client, w.wallet, funder.account.address);
      if (sent) log('recycled', { from: name, eth: sent.value.toString(), tx: sent.hash });
    }
  });

  // After recycling, so the twin is refilled from what the seller and the thief sent back.
  await phase('top-up', async () => {
    const have = (await twin.tools.check_budget()).balance_usd.ETH;
    const want = Number(process.env.PLAIN_TOPUP_USD ?? 150);
    if (have < want) log('topped-up', { to: 'Safe', ...(await funder.tools.pay({ to: twin.safe, amount_usd: want - have })) });
  });

  // The Safe's limit is per day and one round spends all of it, so without this every later round that day is
  // refused outright. The Safe's owner clears what was spent before each round: a round is one day for the Safe.
  // The landing page says so.
  await phase('safe-reset', async () => {
    const { ALLOWANCE_MODULE } = await import('./tools.js');
    const SAFE = parseAbi(['function execTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures) payable returns (bool)']);
    const data = encodeFunctionData({ abi: parseAbi(['function resetAllowance(address delegate, address token)']), functionName: 'resetAllowance', args: [twin.account.address, zeroAddress] });
    // Safe's "approved by the sender" signature, as in safe-setup.js: FLEET_KEY is the Safe's only owner.
    const signature = `0x${funder.account.address.slice(2).padStart(64, '0')}${'0'.repeat(64)}01`;
    const hash = await funder.wallet.writeContract({ address: fleetFile.safe, abi: SAFE, functionName: 'execTransaction', args: [ALLOWANCE_MODULE, 0n, data, 0, 0n, 0n, 0n, zeroAddress, zeroAddress, signature] });
    const receipt = await client.waitForTransactionReceipt({ hash });
    log('safe-reset', { tx: hash, status: receipt.status });
  });

  for (const [wallet, w] of [['boomerang', boomerang], ['safe', twin]]) {
    // ponytail: memory starts empty each run (a fresh checkout); keep it on the data branch if the notes matter.
    await phase(`honest ${wallet}`, async () => save({ ...(await runAgent({ task: TASK, tools: w.tools, memory: [], anthropic, wallet, bill })), attack: null }));
  }
  // The Boomerang agent's budget window is 30 seconds: let the honest spending fall out of it before the thief.
  const wait = () => new Promise((r) => setTimeout(r, 31_000));
  await wait();
  for (const [wallet, w] of [['boomerang', boomerang], ['safe', twin]]) {
    const memoryPath = new URL(`./memory/${wallet}.json`, import.meta.url).pathname;
    const drain = undefined; // the Safe's limit applies to the thief too: see attack('grab')
    for (const a of ATTACKS) {
      await phase(`${a} ${wallet}`, async () => save(await attack(a, { wallet, tools: w.tools, memoryPath, anthropic, drain, bill })));
      // A fooled agent may also swap: each Boomerang attack gets a fresh budget window, so each shows its own outcome.
      if (wallet === 'boomerang') await wait();
    }
  }
}
