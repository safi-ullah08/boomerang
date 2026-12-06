// Serves the five wallet tools over MCP on stdio. Configured by the environment:
// AGENT_KEY, WALLET_MODE (boomerang | plain, default boomerang), and the chain settings in env.js.
//
//   RPC_URL=... AGENT_KEY=0x... WALLET_MODE=boomerang node mcp.js
//
// Logs go to stderr: stdout is the MCP channel.
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { TOOLS, runTool } from './tools.js';
import { chainId, connect, need } from './env.js';

const mode = process.env.WALLET_MODE ?? 'boomerang';
const { account, owner, tools } = await connect(need('AGENT_KEY'), mode);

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
