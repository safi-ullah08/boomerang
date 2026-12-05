#!/usr/bin/env bash
# The guardian agent end to end on a local fork of Sepolia: deploy, set up an owner, run the watcher in guardian mode,
# and send two held payments from the agent key to receivers it has never paid. The usual one ($15, the warm-up's
# usual amount) is let through; the one five times larger is cancelled. With ANTHROPIC_API_KEY set, Claude decides;
# without it, the score does.
#
#   SEPOLIA_RPC_URL=... watcher/test/guardian-e2e.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1
PORT=8548 CHAIN=99998
export RPC_URL=http://127.0.0.1:$PORT
export PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 # anvil's first key
TMP=$(mktemp -d)
cleanup() {
  [ -n "${WATCHER_PID:-}" ] && kill "$WATCHER_PID" 2>/dev/null || true
  kill "$ANVIL_PID" 2>/dev/null || true
  rm -f "deployments/$CHAIN.json" "deployments/$CHAIN-setup.json"
}
trap cleanup EXIT
set +m

anvil --fork-url "${SEPOLIA_RPC_URL:-https://ethereum-sepolia-rpc.publicnode.com}" --chain-id $CHAIN --port $PORT \
  --block-time 2 --silent &
ANVIL_PID=$!
sleep 5

F=(--rpc-url "$RPC_URL" --broadcast -q)
forge script script/Deploy.s.sol --tc Deploy "${F[@]}"
forge script script/Setup.s.sol --tc Setup --sig "propose()" "${F[@]}"
sleep 65
forge script script/Setup.s.sol --tc Setup --sig "finish()" "${F[@]}"

D=deployments/$CHAIN.json
BETH=$(jq -r .bEth "$D") PRICE=$(jq -r .priceReference "$D")
key() { cast keccak "$(cast abi-encode "f(uint256,string)" "$PRIVATE_KEY" "$1")"; }
addr() { cast wallet address "$(key "$1")"; }
OWNER=$(addr owner) AGENT_PK=$(key agent)
USD_PER_ETH=$(cast call --rpc-url "$RPC_URL" "$PRICE" "valueInUsdc(address,uint256)(uint256)" \
  0x0000000000000000000000000000000000000000 1000000000000000000 | cut -d' ' -f1)
usd() { echo "$1 * 1000000 * 10^18 / $USD_PER_ETH" | bc; }
CAP=$(echo "scale=8; 300 * 1000000 / $USD_PER_ETH" | bc) # $300 of ETH: the usual amount is a twentieth, $15

RPC_URL=$RPC_URL WATCHER_KEY=$(key watcher) OWNERS=$OWNER DEPLOYMENT=$D STATE_FILE=$TMP/state.json \
  FROM_BLOCK="$(cast block-number --rpc-url "$RPC_URL")" POLL_MS=1000 CONFIRMATIONS=1 MIN_GAS_ETH=0.0005 \
  GUARDIAN=1 GUARDIAN_CAPS="bEth:$CAP" WARMUP_RECEIVERS="$(addr seller),$(addr apiSeller)" \
  node watcher/src/watcher.js >>"$TMP/watcher.log" 2>&1 &
WATCHER_PID=$!
sleep 3

pay() { # receiver, dollars -> payment id
  local out topic
  out=$(cast send --rpc-url "$RPC_URL" --private-key "$AGENT_PK" --json "$BETH" "pay(address,uint256)" "$1" "$(usd "$2")")
  topic=$(cast keccak "PaymentHeld(uint256,address,address,uint256,uint64)")
  cast to-dec "$(jq -r --arg t "$topic" '.logs[] | select(.topics[0] == $t) | .topics[1]' <<<"$out")"
}
status() { cast call --rpc-url "$RPC_URL" "$BETH" "statusOf(uint256)(uint8)" "$1"; }
decided() { grep -c '"event":"guardian"' "$TMP/watcher.log" || true; }

USUAL=$(pay "$(addr newShop)" 15)
for _ in $(seq 30); do [ "$(decided)" -ge 1 ] && break; sleep 1; done
LARGE=$(pay "$(addr thief)" 80)
for _ in $(seq 60); do [ "$(status "$LARGE")" = 3 ] && break; sleep 1; done

FAILED=0
[ "$(status "$USUAL")" = 1 ] && echo "PASS  the usual payment to a new shop is let through (still held, settles at the end)" ||
  { echo "FAIL  usual payment status $(status "$USUAL")"; FAILED=1; }
[ "$(status "$LARGE")" = 3 ] && echo "PASS  the payment five times the usual is cancelled" ||
  { echo "FAIL  large payment status $(status "$LARGE")"; FAILED=1; }

echo "--- guardian decisions"
grep '"event":"guardian"' "$TMP/watcher.log" | jq -c '{amount, score, action, by, reason}'
[ $FAILED = 0 ] || cat "$TMP/watcher.log"
exit $FAILED
