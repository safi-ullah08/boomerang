#!/usr/bin/env bash
# Gives the demo's actors ENS names on Sepolia: registers <NAME>.eth for 28 days, then one subname per actor, each
# resolving to the actor's address. Addresses are derived from PRIVATE_KEY the same way demo.sh derives them.
#
#   RPC_URL=... PRIVATE_KEY=0x... [NAME=boomerangdemo] script/ens.sh
#
# Costs about 0.0003 Sepolia ETH. Run again to point the subnames at new addresses; an existing registration is kept.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RPC_URL:?set RPC_URL}" "${PRIVATE_KEY:?set PRIVATE_KEY}"
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1
NAME=${NAME:-boomerangdemo}

ENS=0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e
CONTROLLER=0xfb3cE5D01e0f33f41DbB39035dB9745962F1f968 # ETHRegistrarController on Sepolia
RESOLVER=0xE99638b40E4Fff0129D56f03b55b6bbC4BBE49b5   # PublicResolver on Sepolia
DURATION=2419200                                      # 28 days, the minimum
ZERO32=0x0000000000000000000000000000000000000000000000000000000000000000
S=(--rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY")
ME=$(cast wallet address "$PRIVATE_KEY")
key() { cast keccak "$(cast abi-encode "f(uint256,string)" "$PRIVATE_KEY" "$1")"; }
addr() { cast wallet address "$(key "$1")"; }
send() { cast send "${S[@]}" "$@" >/dev/null; }

if [ "$(cast call "$CONTROLLER" "available(string)(bool)" "$NAME" --rpc-url "$RPC_URL")" = true ]; then
  echo "== Registering $NAME.eth"
  REG="($NAME,$ME,$DURATION,$(cast keccak "commit:$NAME:$PRIVATE_KEY"),$RESOLVER,[],0,$ZERO32)"
  T="(string,address,uint256,bytes32,address,bytes[],uint8,bytes32)"
  H=$(cast call "$CONTROLLER" "makeCommitment($T)(bytes32)" "$REG" --rpc-url "$RPC_URL")
  if [ "$(cast call "$CONTROLLER" "commitments(bytes32)(uint256)" "$H" --rpc-url "$RPC_URL")" = 0 ]; then
    send "$CONTROLLER" "commit(bytes32)" "$H"
    sleep 70 # the controller's minimum commitment age is 60 seconds
  fi
  PRICE=$(cast call "$CONTROLLER" "rentPrice(string,uint256)((uint256,uint256))" "$NAME" "$DURATION" --rpc-url "$RPC_URL" | tr -d '()' | cut -d' ' -f1)
  send "$CONTROLLER" "register($T)" "$REG" --value $((PRICE * 11 / 10)) # the excess is refunded
fi

PARENT=$(cast namehash "$NAME.eth")
C="deployments/$(cast chain-id --rpc-url "$RPC_URL")-challenge.json"
NAMES=(owner agent watcher seller unknown-seller api-seller)
ADDRS=("$(addr owner)" "$(addr agent)" "$(addr watcher)" "$(addr seller)" "$(addr unknownSeller)" "$(addr apiSeller)")
if [ -f "$C" ]; then NAMES+=(challenge challenge-agent); ADDRS+=("$(jq -r .owner "$C")" "$(jq -r .agent "$C")"); fi

echo "== Subnames"
CALLS=()
for i in "${!NAMES[@]}"; do
  label=${NAMES[$i]} node=$(cast namehash "${NAMES[$i]}.$NAME.eth")
  [ "$(cast call "$ENS" "owner(bytes32)(address)" "$node" --rpc-url "$RPC_URL")" = "$ME" ] ||
    send "$ENS" "setSubnodeRecord(bytes32,bytes32,address,address,uint64)" "$PARENT" "$(cast keccak "$label")" "$ME" "$RESOLVER" 0
  CALLS+=("$(cast calldata "setAddr(bytes32,address)" "$node" "${ADDRS[$i]}")")
done
send "$RESOLVER" "multicall(bytes[])" "[$(IFS=,; echo "${CALLS[*]}")]"
for i in "${!NAMES[@]}"; do
  echo "${NAMES[$i]}.$NAME.eth -> $(cast call "$RESOLVER" "addr(bytes32)(address)" "$(cast namehash "${NAMES[$i]}.$NAME.eth")" --rpc-url "$RPC_URL")"
done
