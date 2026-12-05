#!/usr/bin/env bash
# End to end on a local fork of Sepolia: deploy, set up an owner with a watcher, start the watcher, and check that it
# cancels with no owner action: a held payment to a stranger; payments sent while it was down (it catches up after a
# restart, and the three small ones to one receiver become one batch cancel); and an unwrap the owner did not announce.
# Payments are $15, above the owner's $10 discretionary amount, so each one is held.
#
#   SEPOLIA_RPC_URL=... watcher/test/e2e.sh        (default: a public Sepolia RPC)
set -euo pipefail
cd "$(dirname "$0")/../.."
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1
PORT=8547 CHAIN=99999
export RPC_URL=http://127.0.0.1:$PORT
export PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 # anvil's first key
TMP=$(mktemp -d)
cleanup() {
  [ -n "${WATCHER_PID:-}" ] && kill "$WATCHER_PID" 2>/dev/null || true
  kill "$ANVIL_PID" 2>/dev/null || true
  rm -f "deployments/$CHAIN.json" "deployments/$CHAIN-setup.json"
}
trap cleanup EXIT
set +m # no job-control noise when the watcher is stopped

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

watcher() {
  RPC_URL=$RPC_URL WATCHER_KEY=$(key watcher) OWNERS=$OWNER DEPLOYMENT=$D STATE_FILE=$TMP/state.json \
    FROM_BLOCK=${1:-} POLL_MS=1000 CONFIRMATIONS=1 MIN_GAS_ETH=0.0005 node watcher/src/watcher.js >>"$TMP/watcher.log" 2>&1 &
  WATCHER_PID=$!
}
pay() { # receiver, dollars -> payment id
  local out topic
  out=$(cast send --rpc-url "$RPC_URL" --private-key "$AGENT_PK" --json "$BETH" "pay(address,uint256)" "$1" "$(usd "$2")")
  topic=$(cast keccak "PaymentHeld(uint256,address,address,uint256,uint64)")
  cast to-dec "$(jq -r --arg t "$topic" '.logs[] | select(.topics[0] == $t) | .topics[1]' <<<"$out")"
}
status() { cast call --rpc-url "$RPC_URL" "$BETH" "statusOf(uint256)(uint8)" "$1"; }
FAILED=0
expect_cancelled() { # label, ids...
  local label=$1 id ok
  shift
  for _ in $(seq 30); do
    ok=1
    for id in "$@"; do [ "$(status "$id")" = 3 ] || ok=0; done
    [ $ok = 1 ] && { echo "PASS  $label"; return; }
    sleep 1
  done
  echo "FAIL  $label (statuses: $(for id in "$@"; do printf '%s ' "$(status "$id")"; done))"
  FAILED=1
}

watcher "$(cast block-number --rpc-url "$RPC_URL")"
sleep 3

ONE=$(pay "$(addr stranger)" 15)
expect_cancelled "a held payment to a stranger is cancelled, no owner action" "$ONE"

kill "$WATCHER_PID"
wait "$WATCHER_PID" 2>/dev/null || true
A=$(pay "$(addr attacker)" 15) B=$(pay "$(addr attacker)" 15) C=$(pay "$(addr attacker)" 15)
DOWN=$(pay "$(addr stranger2)" 15)
watcher # resumes from its saved block
expect_cancelled "payments sent while the watcher was down are cancelled after it restarts" "$A" "$B" "$C" "$DOWN"
grep -q '"call":"cancelTo"' "$TMP/watcher.log" && echo "PASS  the three to one receiver went in one batch cancel" ||
  { echo "FAIL  no batch cancel"; FAILED=1; }

# The owner starts an unwrap with its passkey, without telling the watcher.
AMOUNT=$(usd 10) NONCE=7 DEADLINE=$(($(cast block latest --rpc-url "$RPC_URL" -f timestamp) + 3600))
DIGEST=$(cast call --rpc-url "$RPC_URL" "$BETH" "unwrapApprovalDigest((address,address,uint256,uint256,uint64))(bytes32)" \
  "($OWNER,$BETH,$AMOUNT,$NONCE,$DEADLINE)")
SIG=$(cast wallet sign --no-hash --private-key "$(key passkey)" "$DIGEST")
cast send -q --rpc-url "$RPC_URL" --private-key "$(key owner)" "$BETH" \
  "requestUnwrap(uint256,uint256,uint64,bytes)" "$AMOUNT" "$NONCE" "$DEADLINE" "$SIG"
for _ in $(seq 30); do
  P=$(cast call --rpc-url "$RPC_URL" "$BETH" "pendingUnwrapOf(address)((uint256,uint64))" "$OWNER" | tr -d '(' | cut -d, -f1 | cut -d' ' -f1)
  [ "$P" = 0 ] && break
  sleep 1
done
[ "$P" = 0 ] && echo "PASS  an unannounced unwrap is cancelled" || { echo "FAIL  unwrap still pending"; FAILED=1; }

echo "--- watcher log"
cat "$TMP/watcher.log"
exit $FAILED
