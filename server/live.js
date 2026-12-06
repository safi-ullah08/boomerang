// The app with real clients, from environment variables, and an adapter for Vercel's Node functions.
// Required: RPC_URL, ANTHROPIC_API_KEY, FUNDER_KEY, WATCHER_KEY, SESSION_SECRET, ALLOWED_ORIGINS. The rest: README.
import Anthropic from '@anthropic-ai/sdk';
import { createPublicClient, createWalletClient, http } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { sepolia } from 'viem/chains';
import deployment from '../deployments/11155111.json' with { type: 'json' };
import { makeApp } from './core.js';

let app;
export function live() {
  if (app) return app;
  const env = process.env;
  for (const k of ['RPC_URL', 'ANTHROPIC_API_KEY', 'FUNDER_KEY', 'WATCHER_KEY', 'SESSION_SECRET']) if (!env[k]) throw new Error(`set ${k}`);
  const transport = http(env.RPC_URL);
  const wallet = (key) => createWalletClient({ account: privateKeyToAccount(key), chain: sepolia, transport });
  app = makeApp({ env, anthropic: new Anthropic(), client: createPublicClient({ chain: sepolia, transport }), funder: wallet(env.FUNDER_KEY), watcher: wallet(env.WATCHER_KEY), deployment });
  return app;
}

/** A Vercel function for one route. */
export const route = (name) => async (req, res) => {
  const [status, headers, body] = await live()(name, { method: req.method, headers: req.headers, body: req.body });
  for (const [k, v] of Object.entries(headers)) res.setHeader(k, v);
  if (body === null) return res.status(status).end();
  res.status(status).json(body);
};
