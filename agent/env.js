// The wallet tools built from the environment, for mcp.js, agent.js and the thief. Node only.
//
//   RPC_URL, AGENT_KEY, WALLET_MODE (boomerang | plain, default boomerang)
//   Optional: DEPLOYMENT (default ../deployments/<chainId>.json), OWNER (default: the owner the agent key is
//   registered to), ENS_RPC_URL (a Sepolia RPC for names; default RPC_URL on Sepolia, viem's public Sepolia RPC
//   elsewhere).
import { readFileSync } from 'node:fs';
import { createPublicClient, createWalletClient, defineChain, http, parseAbi } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { sepolia } from 'viem/chains';
import { makeTools } from './tools.js';

export const need = (k) => process.env[k] ?? (console.error(`set ${k}`), process.exit(1));
export const rpc = need('RPC_URL');
export const mode = process.env.WALLET_MODE ?? 'boomerang';
if (!['boomerang', 'plain'].includes(mode)) (console.error('WALLET_MODE is boomerang or plain'), process.exit(1));
export const account = privateKeyToAccount(need('AGENT_KEY'));

export const chainId = await createPublicClient({ transport: http(rpc) }).getChainId();
const chain = chainId === sepolia.id ? sepolia : defineChain({
  id: chainId, name: `chain ${chainId}`, nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 }, rpcUrls: { default: { http: [rpc] } },
});
const client = createPublicClient({ chain, transport: http(rpc) });
const wallet = createWalletClient({ account, chain, transport: http(rpc) });
const ensClient = createPublicClient({ chain: sepolia, transport: http(process.env.ENS_RPC_URL ?? (chainId === sepolia.id ? rpc : undefined)) });
const deployment = JSON.parse(readFileSync(process.env.DEPLOYMENT ?? new URL(`../deployments/${chainId}.json`, import.meta.url), 'utf8'));

export let owner = process.env.OWNER;
if (mode === 'boomerang' && !owner) {
  owner = await client.readContract({
    address: deployment.registry, abi: parseAbi(['function ownerOfAgentKey(address key) view returns (address)']),
    functionName: 'ownerOfAgentKey', args: [account.address],
  });
  if (/^0x0+$/.test(owner)) (console.error(`${account.address} is not an agent key: set OWNER or use WALLET_MODE=plain`), process.exit(1));
}

export const tools = makeTools({ client, wallet, ensClient, deployment, mode, owner });
