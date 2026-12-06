// The try-it server on localhost, for manual runs: node --env-file=<file> server/dev.js, then POST to :8787/api/<route>.
import { createServer } from 'node:http';
import { live } from './live.js';

createServer(async (req, res) => {
  let raw = '';
  for await (const c of req) raw += c;
  let body;
  try { body = raw ? JSON.parse(raw) : {}; } catch { body = {}; }
  const [status, headers, out] = await live()(req.url.replace(/^\/api\//, '').split('?')[0], { method: req.method, headers: req.headers, body });
  res.writeHead(status, { ...headers, ...(out ? { 'content-type': 'application/json' } : {}) }).end(out ? JSON.stringify(out) : undefined);
}).listen(Number(process.env.PORT ?? 8787), '127.0.0.1');
