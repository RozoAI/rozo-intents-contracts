#!/usr/bin/env bash
# Top up the production flush relayer 0x14d49bD316F4E664FC790996591f5dD8B060AB04 with native BNB on opBNB (204).
# Recipient is hard-coded (no parameter). Cap 0.0003 BNB: the relayer is topped up to at most FUND_AMOUNT_WEI
# (default and maximum 300000000000000), so a rerun sends nothing once it holds that much. The signer always keeps
# >= 0.0005 BNB: if the full top-up would break that floor the amount is REDUCED; if nothing can be spared it refuses.
#
#   script/opbnb-fund-relayer-gas.sh opbnb                    # broadcast
#   script/opbnb-fund-relayer-gas.sh opbnb --simulate 0xSIGNER # read-only plan, public addresses only, no key
#
# Key: script/lib-deployer-key.sh (DEPLOYER_PRIVATE_KEY, DEPLOYER_KEY_FILE + DEPLOYER_KEY_NAME, or Keychain);
# EXPECTED_DEPLOYER aborts on mismatch. Testing only: OPBNB_RPC_URL_OVERRIDE (must still report chainId 204).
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

RELAYER=0x14d49bD316F4E664FC790996591f5dD8B060AB04
OLD_RELAYER=0x37c11340cfb514913664c76ca43a4570c7c5e93b
CAP=300000000000000            # 0.0003 BNB
FLOOR=500000000000000          # 0.0005 BNB stays with the signer
GAS_RESERVE=2100000000000      # 21k gas at 0.1 gwei, same as FundRelayerGas.s.sol
lc() { echo "$1" | tr 'A-F' 'a-f'; }

[[ "$(lc $RELAYER)" != "$(lc $OLD_RELAYER)" ]] || { echo "refusing: recipient is the compromised relayer" >&2; exit 3; }
TARGET=${FUND_AMOUNT_WEI:-$CAP}
[[ "$TARGET" =~ ^[0-9]+$ ]] && (( TARGET > 0 && TARGET <= CAP )) || { echo "refusing: FUND_AMOUNT_WEI must be 1..$CAP" >&2; exit 2; }
[[ "$("$CAST" chain-id --rpc-url "$RPC")" == "204" ]] || { echo "refusing: RPC is not opBNB (chainId 204)" >&2; exit 3; }

plan() {  # $1 signer -> sets AMOUNT, prints balances
  R_BAL=$("$CAST" balance "$RELAYER" --rpc-url "$RPC"); S_BAL=$("$CAST" balance "$1" --rpc-url "$RPC")
  echo "relayer $RELAYER opBNB balance $R_BAL wei; signer $1 balance $S_BAL wei; target $TARGET wei"
  AMOUNT=0
  if (( R_BAL >= TARGET )); then return 0; fi
  AMOUNT=$(( TARGET - R_BAL ))
  local spare=$(( S_BAL - FLOOR - GAS_RESERVE ))
  (( spare < 0 )) && spare=0
  if (( AMOUNT > spare )); then echo "reducing amount $AMOUNT -> $spare to keep the signer at >= $FLOOR wei"; AMOUNT=$spare; fi
  if (( AMOUNT > REMAINING )); then echo "reducing amount $AMOUNT -> $REMAINING (cumulative cap: $SENT_BEFORE wei already sent by earlier runs)"; AMOUNT=$REMAINING; fi
}

# Cumulative cap: sum the value of every earlier broadcast of this script recorded in this checkout.
SENT_BEFORE=0
for f in broadcast/FundRelayerGas.s.sol/204/run-[0-9]*.json; do
  [[ -f "$f" ]] || continue
  for v in $(jq -r '.transactions[].transaction.value // "0x0"' "$f"); do SENT_BEFORE=$(( SENT_BEFORE + v )); done
done
REMAINING=$(( CAP - SENT_BEFORE )); (( REMAINING < 0 )) && REMAINING=0
echo "earlier runs from this checkout sent $SENT_BEFORE wei; remaining under the 0.0003 BNB cap: $REMAINING wei"

if [[ "$MODE" == "--simulate" ]]; then
  ADDR=${3:?signer address required}
  plan "$ADDR"
  if (( R_BAL >= TARGET )); then echo "simulate: relayer already funded, would skip"; exit 0; fi
  (( AMOUNT > 0 )) || { echo "simulate: would refuse, signer cannot spare anything above $FLOOR wei" >&2; exit 4; }
  GAS=$("$CAST" estimate --from "$ADDR" --value "$AMOUNT" "$RELAYER" --rpc-url "$RPC")
  echo "simulate: would send $AMOUNT wei to $RELAYER, gas $GAS at $("$CAST" gas-price --rpc-url "$RPC") wei; nothing sent"
  exit 0
fi

load_deployer_key || exit 4
plan "$SIGNER"
if (( R_BAL >= TARGET )); then unset DEPLOYER_PRIVATE_KEY; echo "relayer already holds >= $TARGET wei, nothing to send"; exit 0; fi
if (( REMAINING == 0 )); then unset DEPLOYER_PRIVATE_KEY; echo "cumulative cap reached ($SENT_BEFORE wei sent by earlier runs), nothing to send"; exit 0; fi
(( AMOUNT > 0 )) || { unset DEPLOYER_PRIVATE_KEY; echo "refusing: signer cannot spare anything above $FLOOR wei" >&2; exit 4; }

LOG_DIR=$(mktemp -d)
export FUND_AMOUNT_WEI=$TARGET FUND_MAX_SEND_WEI=$REMAINING MAINNET_CHAIN_ID=204
"$FORGE" script script/FundRelayerGas.s.sol --rpc-url "$RPC" --broadcast --slow > "$LOG_DIR/bcast.log" 2>&1 \
  || { unset DEPLOYER_PRIVATE_KEY; tail -30 "$LOG_DIR/bcast.log" >&2; echo "broadcast failed; rerun is safe (tops up only the remaining gap)" >&2; exit 6; }
unset DEPLOYER_PRIVATE_KEY MAINNET_CHAIN_ID
if grep -q "relayer already funded to target, skipped" "$LOG_DIR/bcast.log"; then echo "relayer already funded (checked again in forge), nothing sent"
else echo "tx: $(jq -r '.transactions[0].hash' broadcast/FundRelayerGas.s.sol/204/run-latest.json)"; fi
echo "read back: relayer $("$CAST" balance "$RELAYER" --rpc-url "$RPC") wei, signer $("$CAST" balance "$SIGNER" --rpc-url "$RPC") wei"
