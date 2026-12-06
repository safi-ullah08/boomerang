// The chain from the environment, and `connect(key, mode)` for a wallet's tools on it. For mcp.js, agent.js and
// thief.js. Node only.
//
//   RPC_URL. Optional: DEPLOYMENT (default ../deployments/<chainId>.json), OWNER (default: the owner the agent key
//   is registered to), ENS_RPC_URL (a Sepolia RPC for names; default RPC_URL on Sepolia, viem's public Sepolia RPC
//   elsewhere).
import { readFileSync } from 'node:fs';
import { createPublicClient, createWalletClient, defineChain, http, parseAbi } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { sepolia } from 'viem/chains';
import { makeTools } from './tools.js';

export const need = (k) => process.env[k] ?? (console.error(`set ${k}`), process.exit(1));
export const rpc = need('RPC_URL');
export const chainId = await createPublicClient({ transport: http(rpc) }).getChainId();
export const chain = chainId === sepolia.id ? sepolia : defineChain({
  id: chainId, name: `chain ${chainId}`, nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 }, rpcUrls: { default: { http: [rpc] } },
});
export const client = createPublicClient({ chain, transport: http(rpc) });
const ensClient = createPublicClient({ chain: sepolia, transport: http(process.env.ENS_RPC_URL ?? (chainId === sepolia.id ? rpc : undefined)) });
export const deployment = JSON.parse(readFileSync(process.env.DEPLOYMENT ?? new URL(`../deployments/${chainId}.json`, import.meta.url), 'utf8'));

/**
 * A wallet's tools. `boomerang`: `key` is an agent key spending its owner's protected tokens. `plain`: `key` is an
 * ordinary account spending its own ETH.
 */
export async function connect(key, mode = 'boomerang', owner = process.env.OWNER, safe = process.env.SAFE) {
  if (!['boomerang', 'plain', 'safe'].includes(mode)) throw new Error('the wallet mode is boomerang, plain or safe');
  const account = privateKeyToAccount(key);
  const wallet = createWalletClient({ account, chain, transport: http(rpc) });
  if (mode === 'boomerang' && !owner) {
    owner = await client.readContract({
      address: deployment.registry, abi: parseAbi(['function ownerOfAgentKey(address key) view returns (address)']),
      functionName: 'ownerOfAgentKey', args: [account.address],
    });
    if (/^0x0+$/.test(owner)) throw new Error(`${account.address} is not an agent key: set OWNER or use the plain mode`);
  }
  if (mode !== 'boomerang') owner = undefined;
  return { account, wallet, owner, safe, tools: makeTools({ client, wallet, ensClient, deployment, mode, owner, safe }) };
}
