#!/usr/bin/env bash
# Send opBNB USDT (18 decimals) from the signer to ONE address, for a wrong-chain test payment.
#
#   script/opbnb-send-test-usdt.sh opbnb <receiveAddress> <amountUSDT> --i-checked-order <orderId>
#   script/opbnb-send-test-usdt.sh opbnb <receiveAddress> <amountUSDT> --i-checked-order <orderId> --simulate 0xSIGNER
#
# Caps: 0.2 USDT per run, 0.3 USDT cumulative per checkout (sum of earlier broadcast records of this script).
# Built-in denylist of compromised / attacker addresses. --i-checked-order is required and only logged.
# Key: script/lib-deployer-key.sh; EXPECTED_DEPLOYER aborts on mismatch. Testing only: OPBNB_RPC_URL_OVERRIDE.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib-deployer-key.sh
source script/lib-deployer-key.sh

usage() { echo "usage: $0 opbnb <receiveAddress> <amountUSDT> --i-checked-order <orderId> [--simulate 0xSIGNER]" >&2; exit 2; }
[[ "${1:-}" == "opbnb" ]] || { echo "refusing: name the network explicitly" >&2; usage; }
TO=${2:-}; AMT=${3:-}
[[ "${4:-}" == "--i-checked-order" && -n "${5:-}" ]] || { echo "refusing: --i-checked-order <orderId> is required" >&2; usage; }
ORDER=$5
MODE=${6:-}
case "$MODE" in ""|--simulate) ;; *) usage ;; esac
[[ "$TO" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "refusing: receiveAddress is not an EVM address" >&2; exit 2; }
[[ "$AMT" =~ ^[0-9]+(\.[0-9]{1,18})?$ ]] || { echo "refusing: amount must be a decimal USDT amount, e.g. 0.12" >&2; exit 2; }

CAST=${CAST:-arc-cast}
FORGE=${FORGE:-arc-forge}
export CAST FORGE
RPC=${OPBNB_RPC_URL_OVERRIDE:-https://opbnb-mainnet-rpc.bnbchain.org}
[[ -n "${OPBNB_RPC_URL_OVERRIDE:-}" ]] && echo "WARNING: OPBNB_RPC_URL_OVERRIDE set, using $RPC (testing only)"
USDT=0x9e5AAC1Ba1a2e6aEd6b32689DFcF62A509Ca96f3
PER_RUN_CAP=200000000000000000      # 0.2 USDT
TOTAL_CAP=300000000000000000        # 0.3 USDT per checkout
lc() { echo "$1" | tr 'A-F' 'a-f'; }

DENY=(
  0x37c11340cfb514913664c76ca43a4570c7c5e93b   # old flush relayer, compromised
  0x4a19fa0046fd25d0604a389d0553eac6a4b39c20   # attacker receiver 2026-11-24
  0x4e3e0a353dc7a5c24a133ab246de08a177f6cd4c   # attacker receiver 2026-11-25
  0xf621ee3bae3cbe924ec05f795d14e31384bd11b6   # attacker aggregation 2026-06-26
  0x5772fbe7a7817ef7f586215ca8b23b8dd22c8897   # drained wallet
  0x8a633a8a76855bdba41ba33b3ddd64e7f44ca7c3   # probe attacker 2026-11-17
  0xbbca2269b1ebbb859dd4e5f0b024a5b574151b57   # attacker gas wallet
  0x2352fa2970dbadd12d21808db0f56cdec8141739   # compromised mpprouter funder
)
for d in "${DENY[@]}"; do [[ "$(lc "$TO")" == "$d" ]] && { echo "refusing: $TO is on the denylist" >&2; exit 3; }; done

AMOUNT_WEI=$("$CAST" to-wei "$AMT" ether)
(( AMOUNT_WEI > 0 && AMOUNT_WEI <= PER_RUN_CAP )) || { echo "refusing: amount must be > 0 and <= 0.2 USDT per run" >&2; exit 2; }
[[ "$("$CAST" chain-id --rpc-url "$RPC")" == "204" ]] || { echo "refusing: RPC is not opBNB (chainId 204)" >&2; exit 3; }
[[ "$("$CAST" call $USDT 'decimals()(uint8)' --rpc-url "$RPC")" == "18" ]] || { echo "refusing: USDT decimals != 18" >&2; exit 3; }

SENT_BEFORE=0
command -v jq >/dev/null || { echo "refusing: jq is required for the cumulative cap" >&2; exit 2; }
for f in broadcast/SendTestUsdtOpbnb.s.sol/204/run-[0-9]*.json; do
  [[ -f "$f" ]] || continue
  vals=$(jq -r '.transactions[].transaction.input' "$f") || { echo "refusing: cannot parse $f" >&2; exit 2; }
  for inp in $vals; do  # transfer(address,uint256): selector + 32-byte address + 32-byte amount
    [[ "$inp" == 0xa9059cbb* ]] || { echo "refusing: unexpected record in $f" >&2; exit 2; }
    SENT_BEFORE=$(( SENT_BEFORE + $("$CAST" to-dec "0x${inp:74:64}") ))
  done
done
REMAINING=$(( TOTAL_CAP - SENT_BEFORE )); (( REMAINING < 0 )) && REMAINING=0
MAX=$(( REMAINING < PER_RUN_CAP ? REMAINING : PER_RUN_CAP ))
echo "order (operator-checked): $ORDER; to $TO; amount $AMT USDT ($AMOUNT_WEI wei); earlier runs sent $SENT_BEFORE wei, remaining cap $REMAINING wei"
(( AMOUNT_WEI <= MAX )) || { echo "refusing: amount exceeds the remaining cap ($MAX wei)" >&2; exit 4; }

if [[ "$MODE" == "--simulate" ]]; then
  ADDR=${7:?signer address required}
  BAL=$("$CAST" call $USDT 'balanceOf(address)(uint256)' "$ADDR" --rpc-url "$RPC" | awk '{print $1}')
  echo "simulate: signer $ADDR USDT $BAL wei, BNB $("$CAST" balance "$ADDR" --rpc-url "$RPC") wei"
  (( BAL >= AMOUNT_WEI )) || { echo "simulate: would refuse, signer USDT balance too low" >&2; exit 4; }
  GAS=$("$CAST" estimate --from "$ADDR" $USDT 'transfer(address,uint256)' "$TO" "$AMOUNT_WEI" --rpc-url "$RPC")
  echo "simulate: transfer ok in eth_estimateGas ($GAS gas); nothing sent"; exit 0
fi

load_deployer_key || exit 4
[[ "$(lc "$SIGNER")" != "$(lc "$TO")" ]] || { unset DEPLOYER_PRIVATE_KEY; echo "refusing: receiveAddress is the signer" >&2; exit 3; }
LOG_DIR=$(mktemp -d)
export SEND_TO=$TO SEND_AMOUNT_WEI=$AMOUNT_WEI SEND_MAX_WEI=$MAX MAINNET_CHAIN_ID=204
"$FORGE" script script/SendTestUsdtOpbnb.s.sol --rpc-url "$RPC" --broadcast --slow > "$LOG_DIR/bcast.log" 2>&1 \
  || { unset DEPLOYER_PRIVATE_KEY; tail -30 "$LOG_DIR/bcast.log" >&2; echo "send failed; check the explorer before rerunning" >&2; exit 6; }
unset DEPLOYER_PRIVATE_KEY MAINNET_CHAIN_ID
echo "tx: $(jq -r '.transactions[0].hash' broadcast/SendTestUsdtOpbnb.s.sol/204/run-latest.json)"
echo "read back: $TO USDT $("$CAST" call $USDT 'balanceOf(address)(uint256)' "$TO" --rpc-url "$RPC" | awk '{print $1}'), signer USDT $("$CAST" call $USDT 'balanceOf(address)(uint256)' "$SIGNER" --rpc-url "$RPC" | awk '{print $1}')"
