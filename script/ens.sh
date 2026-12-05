#!/usr/bin/env bash
# Gives each demo actor its own ENS name on Sepolia, through ENSv2: boomerang-owner.eth, boomerang-agent.eth and so
# on, each resolving to the actor's address. Addresses are derived from PRIVATE_KEY the same way demo.sh derives them.
#
#   RPC_URL=... PRIVATE_KEY=0x... script/ens.sh
#
# Steps: one PermissionedResolver for all the names (made through ENS's VerifiableFactory), free MockUSDC for the
# 28-day rent, commit, wait a minute, register, then set every address in one multicall. Costs well under 0.001
# Sepolia ETH in gas. Run it again to point the names at new addresses; names already registered are kept.
# Then the two draft records, read on-chain by src/EnsRecords.sol (deployed here once):
#   ENSIP-28 on boomerang-owner.eth and boomerang-challenge.eth: the agent and the watcher, each with its own signed
#   consent, so anyone can check who an agent answers to.
#   ENSIP-31 on the sellers: which tokens each takes. The trusted and API sellers take bUSDC and bETH; the unknown
#   seller lists only native ETH, so an agent can see it does not take protected tokens.
# Writes deployments/<chain id>-ens.json, which the pages read.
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

echo "== Records (ENSIP-28, ENSIP-31)"
D="deployments/$CHAIN.json"
OLD="deployments/$CHAIN-ens.json"
RECORDS=$( [ -f "$OLD" ] && jq -r '.records // empty' "$OLD" || true)
# A new deployment has a new registry: the verifier checks names against it, so it is made again.
if [ -z "$RECORDS" ] || [ "$(cast code "$RECORDS" --rpc-url "$RPC_URL")" = 0x ] ||
  [ "$(call "$RECORDS" "registry()(address)" | tr '[:upper:]' '[:lower:]')" != "$(jq -r .registry "$D" | tr '[:upper:]' '[:lower:]')" ]; then
  # --constructor-args takes every argument after it, so it goes last.
  RECORDS=$(forge create src/EnsRecords.sol:EnsRecords "${S[@]}" --broadcast --constructor-args "$(jq -r .registry "$D")" |
    awk '/Deployed to:/ {print $3}')
fi
echo "EnsRecords $RECORDS"
EXPIRES=$(($(date +%s) + 365 * 86400))
CALLS=()
# accounts[<chain>] lists the accounts; accounts[<chain>][<account>] holds abi.encode(expiresAt, consent signature).
owned() { # name, then pairs of address and private key
  local name=$1 dnsname node list=() a k digest sig
  dnsname=$(dns "$name") node=$(cast namehash "$name")
  shift
  while [ $# -gt 0 ]; do
    a=$1 k=$2
    shift 2
    list+=("$a")
    digest=$(call "$RECORDS" "consentDigest(bytes32,uint256,address,uint256)(bytes32)" "$node" "$CHAIN" "$a" $EXPIRES)
    sig=$(cast wallet sign --no-hash "$digest" --private-key "$k")
    CALLS+=("$(cast calldata "setData(bytes,string,bytes)" "$dnsname" "accounts[$CHAIN][$(tr '[:upper:]' '[:lower:]' <<<"$a")]" \
      "$(cast abi-encode "f(uint256,bytes)" $EXPIRES "$sig")")")
  done
  CALLS+=("$(cast calldata "setData(bytes,string,bytes)" "$dnsname" "accounts[$CHAIN]" "0x$(for a in "${list[@]}"; do printf '%064s' "${a:2}" | tr ' ' 0; done)")")
  CALLS+=("$(cast calldata "setData(bytes,string,bytes)" "$dnsname" "accounts-chains" "$(cast abi-encode "f(uint256)" "$CHAIN")")")
}
owned boomerang-owner.eth "$(addr agent)" "$(key agent)" "$(addr watcher)" "$(key watcher)"
[ -f "$C" ] && owned boomerang-challenge.eth "$(jq -r .agent "$C")" "$(jq -r .agentKey "$C")" "$(addr watcher)" "$(key watcher)"
# ERC-7930 v1: version 0001, EVM chain type 0000, the chain id's length and bytes, then 20 and the token (or 00).
REF=$(printf '%x' "$CHAIN"); [ $((${#REF} % 2)) -eq 1 ] && REF="0$REF"
erc7930() { printf '00010000%02x%s' $((${#REF} / 2)) "$REF"; if [ -n "${1:-}" ]; then printf '14%s' "$(tr '[:upper:]' '[:lower:]' <<<"${1:2}")"; else printf '00'; fi; }
PROTECTED="0x$(erc7930 "$(jq -r .bUsdc "$D")")$(erc7930 "$(jq -r .bEth "$D")")"
for name in boomerang-seller.eth boomerang-api-seller.eth; do
  CALLS+=("$(cast calldata "setData(bytes,string,bytes)" "$(dns "$name")" payment-preference "$PROTECTED")")
done
CALLS+=("$(cast calldata "setData(bytes,string,bytes)" "$(dns boomerang-unknown-seller.eth)" payment-preference "0x$(erc7930)")")
send "$RESOLVER" "multicall(bytes[])" "[$(IFS=,; echo "${CALLS[*]}")]"

# Read back through the UniversalResolver, the way the policy resolves, and record the names for the owner page.
OUT="{\"resolver\":\"$RESOLVER\",\"records\":\"$RECORDS\",\"names\":{"
for i in "${!LABELS[@]}"; do
  name="${LABELS[$i]}.eth"
  got=$(call "$UR" "resolve(bytes,bytes)(bytes,address)" "$(dns "$name")" "$(cast calldata "addr(bytes32)" "$(cast namehash "$name")")" | head -1)
  echo "$name -> 0x${got: -40}"
  OUT+="\"$name\":\"${ADDRS[$i]}\""
  [ "$i" -lt $((${#LABELS[@]} - 1)) ] && OUT+=","
done
echo "$OUT}}" | jq . >"deployments/$CHAIN-ens.json"

echo "== Checked on-chain by EnsRecords"
# cast swaps any argument ending in .eth for the address it resolves to: encode the calls first to keep the names.
ask() { call "$RECORDS" "$(cast calldata "$@")" | cast abi-decode "f()(bool)" "$(cat)"; }
echo "agent answers to boomerang-owner.eth: $(ask "answersTo(string,address)" boomerang-owner.eth "$(addr agent)")"
echo "watcher watches for boomerang-owner.eth: $(ask "watchesFor(string,address)" boomerang-owner.eth "$(addr watcher)")"
echo "boomerang-seller.eth takes bUSDC: $(ask "accepts(string,address)" boomerang-seller.eth "$(jq -r .bUsdc "$D")")"
echo "boomerang-unknown-seller.eth takes bUSDC: $(ask "accepts(string,address)" boomerang-unknown-seller.eth "$(jq -r .bUsdc "$D")")"
