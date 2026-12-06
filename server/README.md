# Try-it server (#57)

The three things the try-it page (#58) cannot do in the visitor's browser, as Vercel functions in [`api/`](../api). Each needs a key the browser must never see.

| Route | Body | Does |
|---|---|---|
| `POST /api/fund` | `{address}` | Sends `FUND_ETH` Sepolia ETH to a new, empty address. Once per session. |
| `POST /api/model` | `{messages}` | Returns the agent's next turn. The system prompt, tools, model and `max_tokens` are the fleet agent's (`request()` in [`agent/agent.js`](../agent/agent.js)); anything else the browser sends is dropped. Six turns per run, five runs per session. A one-message conversation starts a run. |
| `POST /api/watch` | `{owner}` | Runs the watcher's fixed rule ([`watcher/src/rule.js`](../watcher/src/rule.js)) once for that owner: cancels held payments to receivers it does not trust, and returns them with transaction hashes. |
| `GET` any route | | `{watcher, fund_eth, funded, runs_left}`: the watcher address the visitor appoints, and what is left. |

Every answer carries `session`, a signed token. The page keeps it and sends it back in the `x-session` header. It is not a cookie because the page and the server are on different sites, and browsers block third-party cookies. A refused request is JSON with `error`, a sentence the page can show.

## Limits

| Variable | Default | |
|---|---|---|
| `FUND_ETH` | `0.008` | ETH per visitor: about $300 of bETH at the pool's price, plus gas (a whole setup costs well under 0.0001 ETH in fees) |
| `FUND_PER_IP`, `FUND_DAILY` | 3, 15 | |
| `MODEL_PER_IP`, `MODEL_DAILY` | 60, 600 | model turns |
| `WATCH_PER_SESSION`, `WATCH_PER_IP`, `WATCH_DAILY` | 30, 60, 600 | |
| `WATCH_BLOCKS` | 600 | how far back the watcher looks, at most 2,000 |
| `BILL_USD` | 40 | the bill in the agent's prompt |

The per-IP and daily counts are kept in each server instance's memory, so they reset on a cold start. The hard limits are elsewhere: keep only one day's `FUND_DAILY × FUND_ETH` on the funder, and set a spend limit on the API key in the Anthropic console.

## Settings

Required: `RPC_URL`, `ANTHROPIC_API_KEY`, `FUNDER_KEY`, `WATCHER_KEY`, `SESSION_SECRET` (32+ random characters), `ALLOWED_ORIGINS` (comma-separated, such as `https://safi-ullah08.github.io`). The keys are only ever server environment variables; no route returns one or logs one.

- `FUNDER_KEY`: `node agent/fleet.js --key tryFunder` with `FLEET_KEY` set. Address `0xB377Cd60a3eBc9d8682c13A9f128Fe39EbFe2d7d`.
- `WATCHER_KEY`: `node agent/fleet.js --key watcher`, the fleet's watcher. Its key can only cancel, and the fleet keeps its gas topped up.

## Run

```sh
npm install && npm test
node --env-file=<file> server/dev.js     # localhost:8787/api/<route>
```

Deploy: import the repository in Vercel with the repository root as the root directory, and set the variables above. `vercel.json` gives each route 60 seconds; a watch that cancelled one payment took 15.
