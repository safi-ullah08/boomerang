#!/usr/bin/env bash
# Gives each demo actor its own ENS name on Sepolia, through ENSv2: boomerang-owner.eth, boomerang-agent.eth and so
# on, each resolving to the actor's address. Addresses are derived from PRIVATE_KEY the same way demo.sh derives them.
#
#   RPC_URL=... PRIVATE_KEY=0x... script/ens.sh
#
# Steps: one PermissionedResolver for all the names (made through ENS's VerifiableFactory), free MockUSDC for the
# 28-day rent, commit, wait a minute, register, then set every address in one multicall. Costs well under 0.001
# Sepolia ETH in gas. Run it again to point the names at new addresses; names already registered are kept.
# Writes deployments/<chain id>-ens.json, which the owner page reads to show names.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RPC_URL:?set RPC_URL}" "${PRIVATE_KEY:?set PRIVATE_KEY}"
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1

# ENSv2 on Sepolia, from https://docs.ens.domains/learn/deployments
REGISTRAR=0xf633e7fc17e2bbe0d0965d18ec1821dcb754a3d3
USDC=0x240b0316df57887dbbe58b586508b19e633a14aa # MockUSDC: anyone can mint
FACTORY=0xda70306c98e97ece36f997a21368e53298572991
RESOLVER_IMPL=0x115eb53f0c60696633855f90b138178fb40b2b2c
HELPER=0xd453e5bdb62cc3bea84341b1e306319c8ffd7dfe
UR=0xeEeEEEeE14D718C2B47D9923Deab1335E144EeEe
ALL_ROLES=0x1111111111111111111111111111111111111111111111111111111111111111 # each role and its admin role
DURATION=2419200                                                            # 28 days, the minimum
A0=0x0000000000000000000000000000000000000000
Z32=0x0000000000000000000000000000000000000000000000000000000000000000

S=(--rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY")
ME=$(cast wallet address "$PRIVATE_KEY")
CHAIN=$(cast chain-id --rpc-url "$RPC_URL")
key() { cast keccak "$(cast abi-encode "f(uint256,string)" "$PRIVATE_KEY" "$1")"; }
addr() { cast wallet address "$(key "$1")"; }
# A public RPC can lag a block behind and hand out a used nonce: wait and retry those, fail on anything else.
send() {
  local err
  for _ in 1 2 3 4 5 6; do
    if err=$(cast send "${S[@]}" "$@" 2>&1 >/dev/null); then return 0; fi
    grep -qiE "nonce|underpriced|null response|timed out" <<<"$err" || { echo "$err" >&2; return 1; }
    sleep 6
  done
  echo "$err" >&2
  return 1
}
call() { cast call "$@" --rpc-url "$RPC_URL"; }
dns() { python3 -c "import sys;print('0x'+''.join('%02x'%len(l)+l.encode().hex() for l in sys.argv[1].split('.'))+'00')" "$1"; }
secret() { cast keccak "ens:$1:$PRIVATE_KEY"; }

LABELS=(boomerang-owner boomerang-agent boomerang-watcher boomerang-seller boomerang-unknown-seller boomerang-api-seller)
ADDRS=("$(addr owner)" "$(addr agent)" "$(addr watcher)" "$(addr seller)" "$(addr unknownSeller)" "$(addr apiSeller)")
C="deployments/$CHAIN-challenge.json"
if [ -f "$C" ]; then LABELS+=(boomerang-challenge boomerang-challenge-agent); ADDRS+=("$(jq -r .owner "$C")" "$(jq -r .agent "$C")"); fi

echo "== Resolver"
RESOLVER=$(call "$FACTORY" "predictProxyAddress(address,uint256)(address)" "$ME" 1)
if [ "$(cast code "$RESOLVER" --rpc-url "$RPC_URL")" = 0x ]; then
  send "$FACTORY" "deployProxy(address,uint256,bytes)" "$RESOLVER_IMPL" 1 \
    "$(cast calldata "initialize((address,uint256)[],bytes[])" "[($ME,$ALL_ROLES)]" "[]")"
fi
echo "$RESOLVER"

echo "== Registering"
T="(string,address,bytes32,address,address,uint64,bytes32)"
TODO=()
for label in "${LABELS[@]}"; do
  if [ "$(call "$REGISTRAR" "isAvailable(string)(bool)" "$label")" = true ]; then
    TODO+=("$label")
    h=$(call "$REGISTRAR" "makeCommitment$T(bytes32)" "$label" "$ME" "$(secret "$label")" $A0 "$RESOLVER" $DURATION $Z32)
    send "$REGISTRAR" "commit(bytes32)" "$h" 2>/dev/null || echo "$label: commitment already made" # a rerun
  elif [ "$(call "$HELPER" "findExactOwner(bytes)(address)" "$(dns "$label.eth")")" != "$ME" ]; then
    echo "$label.eth belongs to someone else: pick other labels" >&2
    exit 1
  fi
done
if [ ${#TODO[@]} -gt 0 ]; then
  send "$USDC" "mint(address,uint256)" "$ME" $((${#TODO[@]} * 10000000))
  send "$USDC" "approve(address,uint256)" "$REGISTRAR" $((${#TODO[@]} * 10000000))
  sleep 70 # the registrar's minimum commitment age is 60 seconds
  for label in "${TODO[@]}"; do
    send "$REGISTRAR" "register(string,address,bytes32,address,address,uint64,address,bytes32)" \
      "$label" "$ME" "$(secret "$label")" $A0 "$RESOLVER" $DURATION $USDC $Z32
    echo "$label.eth"
  done
fi

echo "== Addresses"
CALLS=()
for i in "${!LABELS[@]}"; do
  CALLS+=("$(cast calldata "setAddress(bytes,uint256,bytes)" "$(dns "${LABELS[$i]}.eth")" 60 "${ADDRS[$i]}")")
done
send "$RESOLVER" "multicall(bytes[])" "[$(IFS=,; echo "${CALLS[*]}")]"

# Read back through the UniversalResolver, the way the policy resolves, and record the names for the owner page.
OUT="{\"resolver\":\"$RESOLVER\",\"names\":{"
for i in "${!LABELS[@]}"; do
  name="${LABELS[$i]}.eth"
  got=$(call "$UR" "resolve(bytes,bytes)(bytes,address)" "$(dns "$name")" "$(cast calldata "addr(bytes32)" "$(cast namehash "$name")")" | head -1)
  echo "$name -> 0x${got: -40}"
  OUT+="\"$name\":\"${ADDRS[$i]}\""
  [ "$i" -lt $((${#LABELS[@]} - 1)) ] && OUT+=","
done
echo "$OUT}}" | jq . >"deployments/$CHAIN-ens.json"
