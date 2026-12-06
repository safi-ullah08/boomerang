// Serves the five wallet tools over MCP on stdio.
//
//   RPC_URL=... AGENT_KEY=0x... WALLET_MODE=boomerang node mcp.js
//
// Optional: DEPLOYMENT (default ../deployments/<chainId>.json), OWNER (default: the owner the agent key is registered
// to), ENS_RPC_URL (a Sepolia RPC for names; default RPC_URL on Sepolia, viem's public Sepolia RPC elsewhere).
// Logs go to stderr: stdout is the MCP channel.
import { readFileSync } from 'node:fs';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { createPublicClient, createWalletClient, defineChain, http, parseAbi } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { sepolia } from 'viem/chains';
import { TOOLS, makeTools, runTool } from './tools.js';

const need = (k) => process.env[k] ?? (console.error(`set ${k}`), process.exit(1));
const rpc = need('RPC_URL');
const mode = process.env.WALLET_MODE ?? 'boomerang';
if (!['boomerang', 'plain'].includes(mode)) (console.error('WALLET_MODE is boomerang or plain'), process.exit(1));
const account = privateKeyToAccount(need('AGENT_KEY'));

const chainId = await createPublicClient({ transport: http(rpc) }).getChainId();
const chain = chainId === sepolia.id ? sepolia : defineChain({
  id: chainId, name: `chain ${chainId}`, nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 }, rpcUrls: { default: { http: [rpc] } },
});
const client = createPublicClient({ chain, transport: http(rpc) });
const wallet = createWalletClient({ account, chain, transport: http(rpc) });
const ensClient = createPublicClient({ chain: sepolia, transport: http(process.env.ENS_RPC_URL ?? (chainId === sepolia.id ? rpc : undefined)) });
const deployment = JSON.parse(readFileSync(process.env.DEPLOYMENT ?? new URL(`../deployments/${chainId}.json`, import.meta.url), 'utf8'));

let owner = process.env.OWNER;
if (mode === 'boomerang' && !owner) {
  owner = await client.readContract({
    address: deployment.registry, abi: parseAbi(['function ownerOfAgentKey(address key) view returns (address)']),
    functionName: 'ownerOfAgentKey', args: [account.address],
  });
  if (/^0x0+$/.test(owner)) (console.error(`${account.address} is not an agent key: set OWNER or use WALLET_MODE=plain`), process.exit(1));
}

const tools = makeTools({ client, wallet, ensClient, deployment, mode, owner });
const server = new Server({ name: 'boomerang-wallet', version: '0.1.0' }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, () => ({
  tools: TOOLS.map(({ input_schema, ...t }) => ({ ...t, inputSchema: input_schema })),
}));
server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
  const result = await runTool(tools, params.name, params.arguments);
  return { content: [{ type: 'text', text: JSON.stringify(result) }], isError: 'error' in result };
});
await server.connect(new StdioServerTransport());
console.error(`boomerang-wallet: ${mode} wallet on chain ${chainId}, agent ${account.address}${owner ? `, owner ${owner}` : ''}`);
