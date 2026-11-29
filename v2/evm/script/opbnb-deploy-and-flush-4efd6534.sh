#!/usr/bin/env bash
# One-shot recovery for order 4efd6534-e2dc-4227-b62d-37672b15c399 on opBNB (chainId 204):
# the customer sent 10.595 USDT to V2 forwarder 0x7a501A4Cc1863Ef51617f2d6A494029b998eeF5E before F2 / P2 existed on
# opBNB. This deploys F2 (if missing), creates P2 (if missing) and flushes the clone to the hub
# 0x05c84533299625Df3Ace2215742124C1644E2705 with cloneForwarderAndFlush. Every step is skipped when already on chain,
# so it is safe to rerun after a partial failure. F2 / P2 addresses do not depend on the signer.
#
#   script/opbnb-deploy-and-flush-4efd6534.sh opbnb             # broadcast to opBNB mainnet
#   script/opbnb-deploy-and-flush-4efd6534.sh opbnb --dry-run   # keyless simulation, no transaction
#
# Key (see script/lib-deployer-key.sh): DEPLOYER_PRIVATE_KEY env, or DEPLOYER_KEY_FILE + DEPLOYER_KEY_NAME (one line
# from a dotenv file, never sourced), or the D2 Keychain item. Never printed, never in argv. Set EXPECTED_DEPLOYER to
# abort unless the key's address matches.
#
# Testing only: OPBNB_RPC_URL_OVERRIDE points every call at another RPC (e.g. an anvil fork of opBNB). The RPC must
# still report chainId 204.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib-deployer-key.sh
source script/lib-deployer-key.sh

if [[ "${1:-}" != "opbnb" ]]; then
  echo "refusing: name the network explicitly: $0 opbnb [--dry-run]" >&2; exit 2
fi
MODE=${2:-}
if [[ -n "$MODE" && "$MODE" != "--dry-run" ]]; then echo "unknown option $MODE" >&2; exit 2; fi

CAST=${CAST:-arc-cast}
FORGE=${FORGE:-arc-forge}
export CAST FORGE

RPC=https://opbnb-mainnet-rpc.bnbchain.org
if [[ -n "${OPBNB_RPC_URL_OVERRIDE:-}" ]]; then
  RPC=$OPBNB_RPC_URL_OVERRIDE
  echo "WARNING: OPBNB_RPC_URL_OVERRIDE set, using $RPC (testing only)"
fi

F2=0xcfa4aff9A884F51997ceE2916b7D31aEE9aFb9f7
P2=0x7E9b8B4662EBB74Ad488E8F69705A27Bfb6EcFD8
HUB=0x05c84533299625Df3Ace2215742124C1644E2705
USDT=0x9e5AAC1Ba1a2e6aEd6b32689DFcF62A509Ca96f3          # opBNB USDT, 18 decimals
CLONE=0x7a501A4Cc1863Ef51617f2d6A494029b998eeF5E
SALT=54181489089661259671686703016414376534427279370888559705464148680036638808647
AMOUNT=10595000000000000000                                # 10.595 USDT (18 decimals)
# Measured on an opBNB fork 2026-11-29: F2 980,105 + P2 416,530 + clone-and-flush 131,482 = 1,528,117 gas.
MEASURED_GAS=1528117
L1_FEE_ALLOWANCE_WEI=${L1_FEE_ALLOWANCE_WEI:-20000000000000}   # 0.00002 BNB for opBNB's L1 data fee

# ---- preflight (read only) ----
GOT=$("$CAST" chain-id --rpc-url "$RPC")
[[ "$GOT" == "204" ]] || { echo "refusing: RPC chainId $GOT, expected 204" >&2; exit 3; }
TOKEN_DEC=$("$CAST" call "$USDT" "decimals()(uint8)" --rpc-url "$RPC")
[[ "$TOKEN_DEC" == "18" ]] || { echo "refusing: USDT decimals $TOKEN_DEC, expected 18" >&2; exit 3; }
CLONE_BAL=$("$CAST" call "$USDT" "balanceOf(address)(uint256)" "$CLONE" --rpc-url "$RPC" | awk '{print $1}')
F2_SIZE=$("$CAST" codesize "$F2" --rpc-url "$RPC")
P2_SIZE=$("$CAST" codesize "$P2" --rpc-url "$RPC")
echo "preflight: chainId=$GOT F2 code=$F2_SIZE bytes P2 code=$P2_SIZE bytes clone USDT=$CLONE_BAL"
if [[ "$CLONE_BAL" != "0" && "$CLONE_BAL" != "$AMOUNT" ]]; then
  echo "refusing: clone USDT balance $CLONE_BAL is neither 0 nor the expected $AMOUNT; check the order before flushing" >&2; exit 3
fi

export SCRIPT=script/RecoverOrderV2.s.sol SIG='recover()'
export RECOVER_SALT=$SALT RECOVER_TOKEN=$USDT RECOVER_IS_USDT=false RECOVER_EXPECT_CLONE=$CLONE RECOVER_EXPECT_AMOUNT=$AMOUNT
export RPC_URL=$RPC
LOG_DIR=$(mktemp -d)

if [[ "$MODE" == "--dry-run" ]]; then
  # Keyless local simulation: no sender, no transaction is built, nothing can be broadcast.
  env -u DEPLOYER_PRIVATE_KEY -u MAINNET_CHAIN_ID "$FORGE" script "$SCRIPT" --sig "$SIG" --rpc-url "$RPC" > "$LOG_DIR/sim.log" 2>&1 \
    || { tail -40 "$LOG_DIR/sim.log" >&2; echo "simulation failed" >&2; exit 5; }
  sed -n '/== Logs ==/,/^$/p' "$LOG_DIR/sim.log" | sed 's/^/sim: /'
  echo "dry run complete, nothing broadcast"; exit 0
fi

# ---- key and signer balance ----
load_deployer_key || exit 4
SIGNER_BAL=$("$CAST" balance "$SIGNER" --rpc-url "$RPC")
GAS_PRICE=$("$CAST" gas-price --rpc-url "$RPC")
# 3x the measured gas at 2x the current gas price, plus the L1 data fee allowance.
MIN_SENDER_WEI=$(( MEASURED_GAS * 3 * GAS_PRICE * 2 + L1_FEE_ALLOWANCE_WEI ))
echo "signer opBNB BNB wei=$SIGNER_BAL, gas price=$GAS_PRICE wei, required (with margin)=$MIN_SENDER_WEI wei"
if [[ "$F2_SIZE" == "0" || "$P2_SIZE" == "0" || "$CLONE_BAL" != "0" ]]; then
  if (( SIGNER_BAL < MIN_SENDER_WEI )); then
    echo "refusing: signer $SIGNER holds $SIGNER_BAL wei BNB on opBNB, needs at least $MIN_SENDER_WEI" >&2; exit 4
  fi
fi
export RECOVER_MIN_SENDER_WEI=$MIN_SENDER_WEI

# ---- simulate with the real sender first (no broadcast), then broadcast ----
script/deploy-mainnet.sh opbnb > "$LOG_DIR/sim.log" 2>&1 || { tail -40 "$LOG_DIR/sim.log" >&2; echo "simulation failed, nothing broadcast" >&2; exit 5; }
sed -n '/== Logs ==/,/^$/p' "$LOG_DIR/sim.log" | sed 's/^/sim: /'
if grep -q "nothing to do" "$LOG_DIR/sim.log"; then
  echo "all steps already on chain, nothing to broadcast"
else
  script/deploy-mainnet.sh opbnb --broadcast > "$LOG_DIR/bcast.log" 2>&1 || { tail -40 "$LOG_DIR/bcast.log" >&2; echo "broadcast failed; rerun this script (completed steps are skipped)" >&2; exit 6; }
  echo "tx hashes:"
  jq -r '.transactions[] | "  \(.transactionType) \(.contractName // .function // "call") \(.hash)"' broadcast/RecoverOrderV2.s.sol/204/recover-latest.json
fi
unset DEPLOYER_PRIVATE_KEY

# ---- read back (independent RPC calls) ----
F2_HASH=$("$CAST" keccak "$("$CAST" code "$F2" --rpc-url "$RPC")")
P2_HASH=$("$CAST" keccak "$("$CAST" code "$P2" --rpc-url "$RPC")")
DEST=$("$CAST" call "$P2" "destination()(address)" --rpc-url "$RPC")
ISPARENT=$("$CAST" call "$F2" "isParent(address)(bool)" "$P2" --rpc-url "$RPC")
CLONE_CALC=$("$CAST" call "$F2" "getCloneAddress(address,uint256)(address)" "$P2" "$SALT" --rpc-url "$RPC")
CLONE_AFTER=$("$CAST" call "$USDT" "balanceOf(address)(uint256)" "$CLONE" --rpc-url "$RPC" | awk '{print $1}')
echo "read back: F2 runtime keccak $F2_HASH"
echo "read back: P2 runtime keccak $P2_HASH"
echo "read back: P2.destination() $DEST, F2.isParent(P2) $ISPARENT"
echo "read back: getCloneAddress(P2, salt) $CLONE_CALC, clone USDT left $CLONE_AFTER"
FAIL=0
[[ "$F2_HASH" == 0x4a6726a2a9012bb4f1bfe84bf7c12edb0b0aebb5a343e657db54a806ff0564de ]] || FAIL=1
[[ "$P2_HASH" == 0x4c384edb455d22a16677307549341859f4a877b37fd6fa7928eed1c896d83641 ]] || FAIL=1
[[ "$(echo "$DEST" | tr 'A-F' 'a-f')" == "$(echo "$HUB" | tr 'A-F' 'a-f')" ]] || FAIL=1
[[ "$ISPARENT" == "true" ]] || FAIL=1
[[ "$(echo "$CLONE_CALC" | tr 'A-F' 'a-f')" == "$(echo "$CLONE" | tr 'A-F' 'a-f')" ]] || FAIL=1
[[ "$CLONE_AFTER" == "0" ]] || FAIL=1
if (( FAIL )); then echo "READ-BACK MISMATCH, see values above" >&2; exit 7; fi
echo "OK: F2 / P2 verified, clone empty, logs in $LOG_DIR"
