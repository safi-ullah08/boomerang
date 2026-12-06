// One-time setup for #59: a Safe the fleet's second agent spends from, under Safe's allowance module.
//
//   RPC_URL=... FLEET_KEY=0x... node safe-setup.js
//
// The deployer key (FLEET_KEY) owns the Safe alone. The agent key (label "plain") becomes the module's delegate with
// a $100-a-day ETH allowance, priced as the fleet prices everything. No receiver allowlist: see the README. Writes
// the Safe's address to deployments/11155111-fleet.json. Each step checks the chain first, so it can be run again.
import { readFileSync, writeFileSync } from 'node:fs';
import { encodeFunctionData, parseAbi, parseEventLogs, zeroAddress } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { derive } from './fleet.js';
import { ALLOWANCE_ABI, ALLOWANCE_MODULE, PRICE_ABI } from './tools.js';

const { client, deployment } = await import('./env.js');
const { createWalletClient, http } = await import('viem');
const { sepolia } = await import('viem/chains');

// Safe 1.4.1, canonical addresses.
const SINGLETON = '0x41675C099F32341bf84BFc5382aF534df5C7461a';
const FACTORY = '0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67';
const SAFE = parseAbi([
  'function setup(address[] owners, uint256 threshold, address to, bytes data, address fallbackHandler, address paymentToken, uint256 payment, address paymentReceiver)',
  'function execTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures) payable returns (bool)',
  'function enableModule(address module)',
  'function isModuleEnabled(address module) view returns (bool)',
]);
const FACTORY_ABI = parseAbi([
  'function createProxyWithNonce(address singleton, bytes initializer, uint256 saltNonce) returns (address)',
  'event ProxyCreation(address indexed proxy, address singleton)',
]);
const MODULE = [...ALLOWANCE_ABI, ...parseAbi([
  'function addDelegate(address delegate)',
  'function getDelegates(address safe, uint48 start, uint8 pageSize) view returns (address[] results, uint48 next)',
  'function setAllowance(address delegate, address token, uint96 allowanceAmount, uint16 resetTimeMin, uint32 resetBaseMin)',
])];
const DAILY_USD = 100n;

const pk = process.env.FLEET_KEY || (console.error('set FLEET_KEY'), process.exit(1));
const owner = privateKeyToAccount(pk);
const agent = privateKeyToAccount(derive(pk, 'plain')).address;
const wallet = createWalletClient({ account: owner, chain: sepolia, transport: http(process.env.RPC_URL) });
const path = new URL('../deployments/11155111-fleet.json', import.meta.url);
const fleet = JSON.parse(readFileSync(path, 'utf8'));
const log = (step, tx) => console.log(step, tx ?? '');

async function sendAndWait(step, request) {
  const hash = await wallet.writeContract(request);
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== 'success') throw new Error(`${step} reverted: ${hash}`);
  log(step, hash);
  return r;
}

if (!fleet.safe) {
  const initializer = encodeFunctionData({ abi: SAFE, functionName: 'setup', args: [[owner.address], 1n, zeroAddress, '0x', zeroAddress, zeroAddress, 0n, zeroAddress] });
  const r = await sendAndWait('create the Safe', (await client.simulateContract({ account: owner, address: FACTORY, abi: FACTORY_ABI, functionName: 'createProxyWithNonce', args: [SINGLETON, initializer, 59n] })).request);
  fleet.safe = parseEventLogs({ abi: FACTORY_ABI, eventName: 'ProxyCreation', logs: r.logs })[0].args.proxy;
  writeFileSync(path, `${JSON.stringify(fleet, null, 2)}\n`);
}
const safe = fleet.safe;
log('Safe', safe);

/** A transaction from the Safe, approved by its only owner by sending it: Safe's "approved by the sender" signature. */
const exec = (step, to, data) => sendAndWait(step, { address: safe, abi: SAFE, functionName: 'execTransaction',
  args: [to, 0n, data, 0, 0n, 0n, 0n, zeroAddress, zeroAddress, `0x${owner.address.slice(2).padStart(64, '0')}${'0'.repeat(64)}01`] });

if (!(await client.readContract({ address: safe, abi: SAFE, functionName: 'isModuleEnabled', args: [ALLOWANCE_MODULE] }))) {
  await exec('enable the allowance module', safe, encodeFunctionData({ abi: SAFE, functionName: 'enableModule', args: [ALLOWANCE_MODULE] }));
}
const [delegates] = await client.readContract({ address: ALLOWANCE_MODULE, abi: MODULE, functionName: 'getDelegates', args: [safe, 0, 10] });
if (!delegates.some((d) => d.toLowerCase() === agent.toLowerCase())) {
  await exec('add the agent as delegate', ALLOWANCE_MODULE, encodeFunctionData({ abi: MODULE, functionName: 'addDelegate', args: [agent] }));
}
const [amount] = await client.readContract({ address: ALLOWANCE_MODULE, abi: MODULE, functionName: 'getTokenAllowance', args: [safe, agent, zeroAddress] });
if (amount === 0n) {
  const ethPrice = await client.readContract({ address: deployment.priceReference, abi: PRICE_ABI, functionName: 'valueInUsdc', args: [zeroAddress, 10n ** 18n] });
  const wei = (DAILY_USD * 1_000_000n * 10n ** 18n) / ethPrice;
  await exec(`allow the agent $${DAILY_USD} of ETH a day`, ALLOWANCE_MODULE, encodeFunctionData({ abi: MODULE, functionName: 'setAllowance', args: [agent, zeroAddress, wei, 1440, 0] }));
}
console.log('done: Safe', safe, 'delegate', agent);
