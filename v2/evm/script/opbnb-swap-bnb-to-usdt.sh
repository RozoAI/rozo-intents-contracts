#!/usr/bin/env bash
# Swap native BNB for USDT on opBNB (204) via PancakeSwap v3 (SwapRouter exactInputSingle, fee 500), output to the
# signer itself, to obtain test USDT. amountOutMinimum = QuoterV2 quote - 1%, deadline now + 300 s.
#
#   script/opbnb-swap-bnb-to-usdt.sh opbnb                     # broadcast
#   script/opbnb-swap-bnb-to-usdt.sh opbnb --simulate 0xSIGNER  # quote only, public address, no key
#
# SWAP_AMOUNT_IN_WEI default 400000000000000 (0.0004 BNB), hard cap 500000000000000 (0.0005 BNB). The signer keeps
# >= 0.0002 BNB after amountIn + gas, otherwise refused. Skipped when the signer already holds >= 0.15 USDT.
# Key: script/lib-deployer-key.sh; EXPECTED_DEPLOYER aborts on mismatch. Testing only: OPBNB_RPC_URL_OVERRIDE.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib-deployer-key.sh
source script/lib-deployer-key.sh

[[ "${1:-}" == "opbnb" ]] || { echo "refusing: name the network explicitly: $0 opbnb [--simulate 0xSIGNER]" >&2; exit 2; }
MODE=${2:-}
case "$MODE" in ""|--simulate) ;; *) echo "unknown option $MODE" >&2; exit 2 ;; esac

CAST=${CAST:-arc-cast}
FORGE=${FORGE:-arc-forge}
export CAST FORGE
RPC=${OPBNB_RPC_URL_OVERRIDE:-https://opbnb-mainnet-rpc.bnbchain.org}
[[ -n "${OPBNB_RPC_URL_OVERRIDE:-}" ]] && echo "WARNING: OPBNB_RPC_URL_OVERRIDE set, using $RPC (testing only)"

USDT=0x9e5AAC1Ba1a2e6aEd6b32689DFcF62A509Ca96f3
CAP=500000000000000
FLOOR=200000000000000           # 0.0002 BNB stays with the signer
GAS_RESERVE=50000000000000      # 0.00005 BNB for the swap tx (≈150k gas; opBNB ~0.001 gwei, generous)
SKIP_USDT=150000000000000000    # 0.15 USDT (18 decimals)
AMOUNT=${SWAP_AMOUNT_IN_WEI:-400000000000000}
[[ "$AMOUNT" =~ ^[0-9]+$ ]] && (( AMOUNT > 0 && AMOUNT <= CAP )) || { echo "refusing: SWAP_AMOUNT_IN_WEI must be 1..$CAP" >&2; exit 2; }
[[ "$("$CAST" chain-id --rpc-url "$RPC")" == "204" ]] || { echo "refusing: RPC is not opBNB (chainId 204)" >&2; exit 3; }
export SWAP_AMOUNT_IN_WEI=$AMOUNT

check() {  # $1 address; sets SKIP / OK
  S_BNB=$("$CAST" balance "$1" --rpc-url "$RPC")
  S_USDT=$("$CAST" call "$USDT" "balanceOf(address)(uint256)" "$1" --rpc-url "$RPC" | awk '{print $1}')
  echo "signer $1: BNB $S_BNB wei, USDT $S_USDT (18 dec); amountIn $AMOUNT wei"
  SKIP=0; (( S_USDT >= SKIP_USDT )) && SKIP=1
  LEFT=$(( S_BNB - AMOUNT - GAS_RESERVE ))
}

LOG_DIR=$(mktemp -d)
if [[ "$MODE" == "--simulate" ]]; then
  ADDR=${3:?signer address required}
  check "$ADDR"
  (( SKIP )) && { echo "simulate: signer already holds >= 0.15 USDT, would skip"; exit 0; }
  env -u DEPLOYER_PRIVATE_KEY "$FORGE" script script/SwapBnbToUsdtOpbnb.s.sol --sig 'quote()' --rpc-url "$RPC" > "$LOG_DIR/q.log" 2>&1 \
    || { tail -30 "$LOG_DIR/q.log" >&2; echo "simulate: on-chain checks or quote failed" >&2; exit 5; }
  echo "simulate: contract checks ok; $(grep -E 'quote-amount-out|quote-min-out' "$LOG_DIR/q.log" | tr -s ' ' | tr '\n' ';')"
  (( LEFT >= FLOOR )) || { echo "simulate: would refuse, signer would keep $LEFT wei < $FLOOR" >&2; exit 4; }
  echo "simulate: signer would keep about $LEFT wei BNB; nothing sent"; exit 0
fi

load_deployer_key || exit 4
check "$SIGNER"
if (( SKIP )); then unset DEPLOYER_PRIVATE_KEY; echo "signer already holds >= 0.15 USDT, skipping swap"; exit 0; fi
(( LEFT >= FLOOR )) || { unset DEPLOYER_PRIVATE_KEY; echo "refusing: signer would keep $LEFT wei BNB < $FLOOR" >&2; exit 4; }

export MAINNET_CHAIN_ID=204
"$FORGE" script script/SwapBnbToUsdtOpbnb.s.sol --rpc-url "$RPC" --broadcast --slow > "$LOG_DIR/bcast.log" 2>&1 \
  || { unset DEPLOYER_PRIVATE_KEY; tail -30 "$LOG_DIR/bcast.log" >&2; echo "swap failed; rerun skips once >= 0.15 USDT arrived" >&2; exit 6; }
unset DEPLOYER_PRIVATE_KEY MAINNET_CHAIN_ID
echo "tx: $(jq -r '.transactions[0].hash' broadcast/SwapBnbToUsdtOpbnb.s.sol/204/run-latest.json)"
echo "read back: signer BNB $("$CAST" balance "$SIGNER" --rpc-url "$RPC") wei, USDT $("$CAST" call "$USDT" "balanceOf(address)(uint256)" "$SIGNER" --rpc-url "$RPC" | awk '{print $1}')"
