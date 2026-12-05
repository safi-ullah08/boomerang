#!/usr/bin/env bash
# The Boomerang demo, from a clean deployment, as real transactions.
#
#   RPC_URL=... PRIVATE_KEY=0x... [ETHERSCAN_API_KEY=...] script/demo.sh
#
# PRIVATE_KEY pays for everything, needs about 0.02 Sepolia ETH, and every demo actor's key is derived from it.
# With ETHERSCAN_API_KEY set, the contracts are verified as they are deployed. Set SKIP_DEPLOY=1 to reuse the
# deployment in deployments/<chain id>.json (the setup still runs, so use a fresh PRIVATE_KEY).
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RPC_URL:?set RPC_URL}" "${PRIVATE_KEY:?set PRIVATE_KEY}"
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1

CHAIN=$(cast chain-id --rpc-url "$RPC_URL")
D="deployments/$CHAIN.json"
# Sepolia charges far more for new code and storage than forge's local simulation (about 7x for a deployment), so
# its gas estimates are scaled up. Only the gas used is paid.
F=(--rpc-url "$RPC_URL" --broadcast --slow -q --gas-estimate-multiplier 1000)

if [ -z "${SKIP_DEPLOY:-}" ]; then
  echo "== Deploying"
  forge script script/Deploy.s.sol --tc Deploy "${F[@]}" ${ETHERSCAN_API_KEY:+--verify --etherscan-api-key "$ETHERSCAN_API_KEY"}
fi
a() { jq -r ".$1" "$D"; }
REG=$(a registry) POLICY=$(a policy) BETH=$(a bEth) BUSDC=$(a bUsdc) USDC=$(a usdc) JUNK=$(a junk) PRICE=$(a priceReference)

echo "== Setup 1/2: fund the actors, register the owner, wrap ETH, appoint the watcher, propose the agent and its rules"
forge script script/Setup.s.sol --tc Setup --sig "propose()" "${F[@]}"
echo "   waiting out the $(a delay)s loosening delay (shortened for the demo)"
sleep $(($(a delay) + 20))
echo "== Setup 2/2: the agent key and its rules take effect"
forge script script/Setup.s.sol --tc Setup --sig "finish()" "${F[@]}"

# The same derivation as script/Setup.s.sol: keccak256(abi.encode(PRIVATE_KEY, label)).
key() { cast keccak "$(cast abi-encode "f(uint256,string)" "$PRIVATE_KEY" "$1")"; }
addr() { cast wallet address "$(key "$1")"; }
OWNER=$(addr owner) AGENT_PK=$(key agent) WATCHER_PK=$(key watcher)
SELLER=$(addr seller) UNKNOWN=$(addr unknownSeller) API=$(addr apiSeller) ATTACKER=$(addr attacker)

# Error names by selector, from every contract the demo calls.
ERRORS=$(for c in ProtectedToken Policy KeyRegistry Vault SwapAdapter; do forge inspect "$c" errors --json; done | jq -s add)
reason() { # why a call reverts, by name
  local data
  data=$(cast call --rpc-url "$RPC_URL" --from "$(cast wallet address "$1")" "${@:2}" 2>&1 | grep -oE '0x[0-9a-fA-F]{8}' | head -1 || true)
  jq -r --arg s "${data#0x}" 'to_entries[] | select(.value == $s) | .key' <<<"$ERRORS" | head -1
}
LAST_RECEIPT="" LAST_BLOCK=latest
# A read at the block of the last step. A public RPC spreads calls over servers that can lag a few blocks, so a read
# of "latest" can come back stale; a server that has not seen the block yet errors, and the read is tried again.
read_at() {
  local i out
  for i in 1 2 3 4 5 6; do
    out=$(cast call --rpc-url "$RPC_URL" --block "$LAST_BLOCK" "$@" 2>/dev/null) && { cut -d' ' -f1 <<<"$out"; return; }
    sleep 3
  done
  echo "?"
}
step() { # label, key, contract, signature, args... : one real transaction, even when it must fail
  local label=$1 pk=$2
  shift 2
  local why out status hash
  why=$(reason "$pk" "$@")
  out=$(cast send --rpc-url "$RPC_URL" --private-key "$pk" --gas-limit 15000000 --json "$@" 2>/dev/null || true)
  LAST_RECEIPT=$out
  LAST_BLOCK=$(cast to-dec "$(jq -r '.blockNumber // "0x0"' <<<"$out")")
  status=$(jq -r '.status // empty' <<<"$out")
  hash=$(jq -r '.transactionHash // empty' <<<"$out")
  if [ "$status" = "0x1" ]; then
    printf '   OK      %s\n' "$label"
  else
    printf '   FAILED  %s -> %s\n' "$label" "${why:-reverted}"
  fi
  printf '           tx %s\n' "$hash"
}
held_log() { # the last receipt's PaymentHeld event
  jq -c --arg t "$(cast keccak "PaymentHeld(uint256,address,address,uint256,uint64)")" \
    '.logs[] | select(.topics[0] == $t)' <<<"$LAST_RECEIPT"
}
bal() { read_at "$1" "balanceOf(address)(uint256)" "$2"; }
held() { read_at "$1" "heldBalanceOf(address)(uint256)" "$2"; }
eth() { cast call --rpc-url "$RPC_URL" "$PRICE" "valueInUsdc(address,uint256)(uint256)" "0x0000000000000000000000000000000000000000" 1000000000000000000 | cut -d' ' -f1; }
USD_PER_ETH=$(eth)
usd() { echo "$1 * 1000000 * 10^18 / $USD_PER_ETH" | bc; } # dollars -> wei of ETH
budget() { read_at "$POLICY" "remaining(address,address)(uint256)" "$OWNER" "$(addr agent)"; }

echo
echo "Owner $OWNER, agent $(addr agent), ETH at \$$((USD_PER_ETH / 1000000)) (30-minute average)."
echo "Budget: 100 USDC a day, 10 of it discretionary. Hold: 3 minutes."

# With names from script/ens.sh for these actors: the agent reads who it answers to (ENSIP-28) and whether each
# seller takes bETH (ENSIP-31), on-chain through src/EnsRecords.sol, before it pays.
E="deployments/$CHAIN-ens.json"
if [ -f "$E" ] && [ "$(jq -r '.names["boomerang-owner.eth"] // empty' "$E" | tr '[:upper:]' '[:lower:]')" = "$(tr '[:upper:]' '[:lower:]' <<<"$OWNER")" ]; then
  RECORDS=$(jq -r .records "$E")
  # cast swaps any argument ending in .eth for its address: encode the calls first to keep the names.
  ask() { cast abi-decode "f()(bool)" "$(cast call --rpc-url "$RPC_URL" "$RECORDS" "$(cast calldata "$@")")"; }
  echo
  echo "== The agent checks names before it pays (ENS)"
  echo "   agent answers to boomerang-owner.eth (registry and name agree, with the agent's consent): $(ask "answersTo(string,address)" boomerang-owner.eth "$(addr agent)")"
  for n in boomerang-seller.eth boomerang-unknown-seller.eth boomerang-api-seller.eth; do
    echo "   $n takes bETH: $(ask "accepts(string,address)" "$n" "$BETH")"
  done
fi

echo
echo "== Honest payments"
step "Agent pays the trusted seller \$20: settles at once" "$AGENT_PK" "$BETH" "pay(address,uint256)" "$SELLER" "$(usd 20)"
echo "           seller holds $(bal "$BETH" "$SELLER") wei bETH, settled"
step "Agent pays an unknown seller \$20: held" "$AGENT_PK" "$BETH" "pay(address,uint256)" "$UNKNOWN" "$(usd 20)"
LOG=$(held_log)
HELD_ID=$(cast to-dec "$(jq -r '.topics[1]' <<<"$LOG")")
ENDS=$(cast abi-decode "f()(uint256,uint64)" "$(jq -r .data <<<"$LOG")" | tail -1 | cut -d' ' -f1)
echo "           unknown seller: $(bal "$BETH" "$UNKNOWN") settled, $(held "$BETH" "$UNKNOWN") wei held (payment $HELD_ID)"
step "Agent swaps \$20 of bETH for bUSDC on Uniswap" "$AGENT_PK" "$BETH" "swap(address,uint256)" "$USDC" "$(usd 20)"
echo "           owner now holds $(bal "$BUSDC" "$OWNER") bUSDC units, still protected"
step "Agent pays a new API seller \$5 from the discretionary budget: instant" "$AGENT_PK" "$BETH" "pay(address,uint256)" "$API" "$(usd 5)"
echo "           budget left: $(budget) USDC units"

echo
echo "== The agent is hijacked"
step "Attacker sends everything to itself" "$AGENT_PK" "$BETH" "pay(address,uint256)" "$ATTACKER" "$(bal "$BETH" "$OWNER")"
for i in 1 2 3 4; do
  step "Attacker sends small payment $i of \$15" "$AGENT_PK" "$BETH" "pay(address,uint256)" "$ATTACKER" "$(usd 15)"
done
echo "           attacker: $(bal "$BETH" "$ATTACKER") settled, $(held "$BETH" "$ATTACKER") wei held; owner $(bal "$BETH" "$OWNER")"
step "Watcher cancels everything sent to the attacker, without the owner" "$WATCHER_PK" "$BETH" "cancelTo(address,address)" "$OWNER" "$ATTACKER"
echo "           attacker: $(held "$BETH" "$ATTACKER") wei held; owner back to $(bal "$BETH" "$OWNER")"
step "Attacker adds itself to the trusted list" "$AGENT_PK" "$POLICY" "setTrusted(address,address,bool,bytes[])" "$OWNER" "$ATTACKER" true "[]"
step "Attacker unwraps" "$AGENT_PK" "$BETH" "requestUnwrap(uint256,uint256,uint64,bytes)" 0 0 0 0x
step "Attacker swaps the owner's bETH into its junk token" "$AGENT_PK" "$BETH" "swap(address,uint256)" "$JUNK" "$(usd 5)"

echo
echo "== The hold ends"
while [ "$(cast block latest --rpc-url "$RPC_URL" -f timestamp)" -le "$ENDS" ]; do sleep 10; done
LAST_BLOCK=latest
STATUS=$(cast call --rpc-url "$RPC_URL" "$BETH" "statusOf(uint256)(uint8)" "$HELD_ID")
echo "   payment $HELD_ID is now $([ "$STATUS" = 2 ] && echo settled || echo "status $STATUS"), with no transaction"
echo "   unknown seller: $(bal "$BETH" "$UNKNOWN") wei settled, $(held "$BETH" "$UNKNOWN") held"
