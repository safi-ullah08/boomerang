#!/usr/bin/env bash
# The guardian agent's demo on Hedera testnet, end to end. Each step is skipped when already done, so rerun freely.
#
#   PRIVATE_KEY=0x... script/hedera.sh          # deploy, set up, wrap, make the HCS topic, run the demo
#   PRIVATE_KEY=0x... script/hedera.sh demo     # the demo again
#
# Needs about 120 testnet HBAR at the deployer's 0x address (https://portal.hedera.com/faucet gives 100 a day; a portal
# account gives 1,000). With ANTHROPIC_API_KEY set, Claude decides; without it, the score does.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${PRIVATE_KEY:?set PRIVATE_KEY}"
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1
export RPC_URL=${RPC_URL:-https://testnet.hashio.io/api}
D=deployments/296.json
WHBAR_CONTRACT=0x0000000000000000000000000000000000003aD1 # 0.0.15057: deposit() wraps HBAR into the WHBAR token
key() { cast keccak "$(cast abi-encode "f(uint256,string)" "$PRIVATE_KEY" "$1")"; }
addr() { cast wallet address "$(key "$1")"; }
send() { cast send -q --rpc-url "$RPC_URL" "$@"; }
call() { cast call --rpc-url "$RPC_URL" "$@"; }
F=(--rpc-url "$RPC_URL" --broadcast --skip-simulation --slow -q)
OWNER=$(addr owner)

# The deploy script writes the file before it broadcasts, so a failed deploy leaves one: check for code too.
if [ ! -f "$D" ] || [ "$(cast code "$(jq -r .registry "$D")" --rpc-url "$RPC_URL")" = 0x ]; then
  echo "== Deploying"
  forge script script/DeployHedera.s.sol --tc DeployHedera "${F[@]}"
fi
WHBAR=$(jq -r .whbar "$D") BWHBAR=$(jq -r .bWhbar "$D") VAULT=$(jq -r .whbarVault "$D")

if [ "$(call "$(jq -r .registry "$D")" "isWatcher(address,address)(bool)" "$OWNER" "$(addr watcher)")" != true ]; then
  echo "== Setting up the owner"
  forge script script/DeployHedera.s.sol --tc SetupHedera --sig "propose()" "${F[@]}"
  sleep 70
  forge script script/DeployHedera.s.sol --tc SetupHedera --sig "finish()" "${F[@]}"
fi

if [ "$(call "$BWHBAR" "balanceOf(address)(uint256)" "$OWNER" | cut -d' ' -f1)" = 0 ]; then
  echo "== Wrapping 10 HBAR for the owner"
  send --private-key "$PRIVATE_KEY" "$OWNER" --value 15ether # the 10 to wrap, and gas: each call costs over 1 HBAR
  send --private-key "$(key owner)" "$WHBAR_CONTRACT" "deposit()" --value 10ether
  send --private-key "$(key owner)" "$WHBAR" "approve(address,uint256)" "$VAULT" 1000000000
  send --private-key "$(key owner)" "$BWHBAR" "wrap(uint256)" 1000000000 # WHBAR has 8 decimals
fi

TOPIC_FILE=deployments/296-hcs.txt
if [ ! -f "$TOPIC_FILE" ]; then
  echo "== Making the HCS topic"
  HEDERA_KEY=$(key watcher) node watcher/src/hcs.js create >"$TOPIC_FILE"
fi
TOPIC=$(cat "$TOPIC_FILE")
echo "HCS topic $TOPIC: https://hashscan.io/testnet/topic/$TOPIC"

# ---------------------------------------------------------------- demo
# The usual payment is $0.05 of WHBAR; the owner's cap is twenty times that, which is also where the warm-up history
# takes its usual amount from. The large payment is five times the usual.
PRICE=$(jq -r .priceReference "$D")
USD_PER_WHBAR=$(call "$PRICE" "valueInUsdc(address,uint256)(uint256)" "$WHBAR" 100000000 | cut -d' ' -f1) # per 1 WHBAR
whbar() { echo "$1 * 100000000 / $USD_PER_WHBAR" | bc; } # USDC units -> WHBAR units
CAP=$(echo "scale=8; 1000000 / $USD_PER_WHBAR" | bc) # $1, in whole WHBAR

LOG=$(mktemp)
RPC_URL=$RPC_URL WATCHER_KEY=$(key watcher) OWNERS=$OWNER DEPLOYMENT=$D STATE_FILE="$LOG.state" \
  FROM_BLOCK="$(cast block-number --rpc-url "$RPC_URL")" POLL_MS=3000 CONFIRMATIONS=2 MIN_GAS_ETH=1 \
  GUARDIAN=1 GUARDIAN_CAPS="bEth:$CAP" WARMUP_RECEIVERS="$(addr seller),$(addr apiSeller)" \
  HCS_TOPIC=$TOPIC HEDERA_KEY=$(key watcher) node watcher/src/watcher.js >"$LOG" 2>&1 &
WATCHER=$!
trap 'kill $WATCHER 2>/dev/null || true' EXIT
sleep 5

pay() { # receiver, USDC units -> payment id
  local out topic
  out=$(cast send --rpc-url "$RPC_URL" --private-key "$(key agent)" --json "$BWHBAR" "pay(address,uint256)" "$1" "$(whbar "$2")")
  topic=$(cast keccak "PaymentHeld(uint256,address,address,uint256,uint64)")
  cast to-dec "$(jq -r --arg t "$topic" '.logs[] | select(.topics[0] == $t) | .topics[1]' <<<"$out")"
}
decisions() { grep -c '"event":"guardian"' "$LOG" || true; }

echo "== The agent pays \$0.05 to a shop it has never paid"
pay "$(addr "newShop$(date +%s)")" 50000 >/dev/null
for _ in $(seq 60); do [ "$(decisions)" -ge 1 ] && break; sleep 2; done
echo "== The agent pays \$0.25, five times the usual, to another new address"
pay "$(addr "thief$(date +%s)")" 250000 >/dev/null
for _ in $(seq 60); do [ "$(decisions)" -ge 2 ] && grep -q '"event":"\(cancelled\|skipped\)"' "$LOG" && break; sleep 2; done

echo "== Decisions"
grep '"event":"guardian"' "$LOG" | jq -c '{id, amount, score, action, by, model, reason, hcs: .hcs.sequence}'
grep '"event":"cancelled"' "$LOG" | jq -r '"cancelled: https://hashscan.io/testnet/transaction/\(.tx)"'
echo "Audit trail: https://hashscan.io/testnet/topic/$TOPIC"
