#!/usr/bin/env bash
# Deposit native BNB from BSC (56) to the SAME address on opBNB (204) through the official opBNB L1StandardBridge
# proxy 0xF05F0e4362859c3331Cb9395CBC201E3Fa6757Ea, using depositETH(200000, "") which credits msg.sender on opBNB.
#
#   script/bridge-bnb-bsc-to-opbnb.sh bsc --simulate 0xSENDER   # eth_call + eth_estimateGas, public address only, no key
#   script/bridge-bnb-bsc-to-opbnb.sh bsc                       # broadcast on BSC, then wait for the opBNB credit
#   script/bridge-bnb-bsc-to-opbnb.sh bsc --wait-only 0xSENDER  # only wait for the opBNB credit, never deposits
#
# BRIDGE_AMOUNT_WEI (default 1000000000000000 = 0.001 BNB). Refuses if the BSC balance left after amount + gas would be
# below 0.0005 BNB. Skips the deposit (no second deposit on rerun) when the signer already holds >= SKIP_IF_L2_WEI
# (default 0.0005 BNB) on opBNB. Key: see script/lib-deployer-key.sh (env, DEPLOYER_KEY_FILE + DEPLOYER_KEY_NAME, or
# Keychain); EXPECTED_DEPLOYER aborts on a mismatch. Testing only: BSC_RPC_URL_OVERRIDE / OPBNB_RPC_URL_OVERRIDE.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib-deployer-key.sh
source script/lib-deployer-key.sh

[[ "${1:-}" == "bsc" ]] || { echo "refusing: name the source network explicitly: $0 bsc [--simulate|--wait-only] [address]" >&2; exit 2; }
MODE=${2:-}
case "$MODE" in ""|--simulate|--wait-only) ;; *) echo "unknown option $MODE" >&2; exit 2 ;; esac

CAST=${CAST:-arc-cast}
FORGE=${FORGE:-arc-forge}
export CAST FORGE
BSC=${BSC_RPC_URL_OVERRIDE:-https://bsc-dataseed.bnbchain.org}
OPBNB=${OPBNB_RPC_URL_OVERRIDE:-https://opbnb-mainnet-rpc.bnbchain.org}
[[ -n "${BSC_RPC_URL_OVERRIDE:-}${OPBNB_RPC_URL_OVERRIDE:-}" ]] && echo "WARNING: RPC override in use (testing only): BSC=$BSC opBNB=$OPBNB"

L1_BRIDGE=0xF05F0e4362859c3331Cb9395CBC201E3Fa6757Ea
L1_MESSENGER=0xd95D508f13f7029CCF0fb61984d5dfD11b879c4f
PORTAL=0x1876EA7702C0ad0C6A2ae6036DE7733edfBca519
L2_BRIDGE=0x4200000000000000000000000000000000000010
L2_MESSENGER=0x4200000000000000000000000000000000000007
MIN_GAS_LIMIT=200000
AMOUNT=${BRIDGE_AMOUNT_WEI:-1000000000000000}
FLOOR=500000000000000                 # 0.0005 BNB must remain on BSC
SKIP_IF_L2_WEI=${SKIP_IF_L2_WEI:-500000000000000}
TIMEOUT_S=${WAIT_TIMEOUT_S:-1200}
lc() { echo "$1" | tr 'A-F' 'a-f'; }

# ---- chain and bridge checks (read only, both chains) ----
[[ "$("$CAST" chain-id --rpc-url "$BSC")" == "56" ]] || { echo "refusing: BSC RPC is not chainId 56" >&2; exit 3; }
[[ "$("$CAST" chain-id --rpc-url "$OPBNB")" == "204" ]] || { echo "refusing: opBNB RPC is not chainId 204" >&2; exit 3; }
[[ "$(lc "$("$CAST" call $L2_BRIDGE 'OTHER_BRIDGE()(address)' --rpc-url "$OPBNB")")" == "$(lc $L1_BRIDGE)" ]] || { echo "refusing: opBNB L2StandardBridge.OTHER_BRIDGE() != $L1_BRIDGE" >&2; exit 3; }
[[ "$(lc "$("$CAST" call $L2_MESSENGER 'OTHER_MESSENGER()(address)' --rpc-url "$OPBNB")")" == "$(lc $L1_MESSENGER)" ]] || { echo "refusing: L2 messenger mismatch" >&2; exit 3; }
[[ "$(lc "$("$CAST" call $L1_BRIDGE 'messenger()(address)' --rpc-url "$BSC")")" == "$(lc $L1_MESSENGER)" ]] || { echo "refusing: L1 bridge messenger mismatch" >&2; exit 3; }
[[ "$(lc "$("$CAST" call $L1_MESSENGER 'PORTAL()(address)' --rpc-url "$BSC")")" == "$(lc $PORTAL)" ]] || { echo "refusing: L1 messenger portal mismatch" >&2; exit 3; }
echo "bridge checks ok: L1 bridge $L1_BRIDGE <-> L2 bridge $L2_BRIDGE, messenger $L1_MESSENGER, portal $PORTAL"

wait_credit() {  # $1 address, $2 starting opBNB balance
  local start=$2 t=0 now
  echo "waiting for opBNB credit to $1 (start balance $start wei, timeout ${TIMEOUT_S}s)"
  while (( t < TIMEOUT_S )); do
    now=$("$CAST" balance "$1" --rpc-url "$OPBNB")
    if (( now > start )); then echo "opBNB credited: $1 balance $start -> $now wei"; return 0; fi
    sleep 15; t=$((t + 15))
  done
  echo "TIMEOUT: no opBNB credit to $1 after ${TIMEOUT_S}s. Do NOT deposit again; rerun with --wait-only $1 and check the BSC tx on bscscan." >&2
  return 8
}

if [[ "$MODE" == "--wait-only" ]]; then
  ADDR=${3:?address required}
  L2=$("$CAST" balance "$ADDR" --rpc-url "$OPBNB")
  if (( L2 >= SKIP_IF_L2_WEI )); then echo "opBNB balance already $L2 wei >= $SKIP_IF_L2_WEI, done"; exit 0; fi
  wait_credit "$ADDR" "$L2"; exit $?
fi

if [[ "$MODE" == "--simulate" ]]; then
  ADDR=${3:?sender address required}
  BAL=$("$CAST" balance "$ADDR" --rpc-url "$BSC")
  GP=$("$CAST" gas-price --rpc-url "$BSC")
  "$CAST" call --from "$ADDR" --value "$AMOUNT" $L1_BRIDGE "depositETH(uint32,bytes)" $MIN_GAS_LIMIT 0x --rpc-url "$BSC" >/dev/null
  GAS=$("$CAST" estimate --from "$ADDR" --value "$AMOUNT" $L1_BRIDGE "depositETH(uint32,bytes)" $MIN_GAS_LIMIT 0x --rpc-url "$BSC")
  LEFT=$(( BAL - AMOUNT - GAS * GP ))
  echo "simulate: sender $ADDR BSC balance $BAL wei, amount $AMOUNT wei, eth_call ok, estimated gas $GAS at $GP wei = $(( GAS * GP )) wei, left after $LEFT wei"
  (( LEFT >= FLOOR )) || { echo "would refuse: less than $FLOOR wei would remain on BSC" >&2; exit 4; }
  echo "simulate ok, nothing sent"; exit 0
fi

# ---- broadcast ----
load_deployer_key || exit 4
L2=$("$CAST" balance "$SIGNER" --rpc-url "$OPBNB")
if (( L2 >= SKIP_IF_L2_WEI )); then
  unset DEPLOYER_PRIVATE_KEY; echo "opBNB balance of $SIGNER already $L2 wei >= $SKIP_IF_L2_WEI, skipping deposit"; exit 0
fi
# Double-deposit guard: a deposit already sent (but not yet credited on opBNB) must only be waited for.
#  (a) a previous broadcast record from this checkout for the same signer within 24 h
#  (b) an ETHDepositInitiated(from = signer) log on the L1 bridge within the last 4,800 BSC blocks (~1 h)
if [[ "${FORCE_NEW_DEPOSIT:-}" != "1" ]]; then
  REC=broadcast/BridgeBnbToOpbnb.s.sol/56/run-latest.json
  if [[ -f "$REC" ]]; then
    RFROM=$(jq -r '.transactions[0].transaction.from // ""' "$REC"); RTS=$(jq -r '.timestamp // 0' "$REC")
    (( RTS > 100000000000 )) && RTS=$(( RTS / 1000 ))
    if [[ "$(lc "$RFROM")" == "$(lc "$SIGNER")" ]] && (( $(date +%s) - RTS < 86400 )); then
      unset DEPLOYER_PRIVATE_KEY
      echo "refusing: a deposit from $SIGNER was broadcast from this checkout within 24 h (tx $(jq -r '.transactions[0].hash' "$REC")). Run: $0 bsc --wait-only $SIGNER  (FORCE_NEW_DEPOSIT=1 to override)" >&2; exit 9
    fi
  fi
  # bsc-dataseed answers eth_getLogs with nothing; use a logs-capable RPC (override BSC_LOGS_RPC_URL; the fork test
  # points it at the fork). Empty or non-JSON output counts as a failed check.
  LOGS_RPC=${BSC_LOGS_RPC_URL:-${BSC_RPC_URL_OVERRIDE:-https://bsc-rpc.publicnode.com}}
  [[ "$("$CAST" chain-id --rpc-url "$LOGS_RPC")" == "56" ]] || { unset DEPLOYER_PRIVATE_KEY; echo "refusing: logs RPC is not chainId 56" >&2; exit 3; }
  HEAD=$("$CAST" block-number --rpc-url "$LOGS_RPC")
  TOPIC_FROM=0x000000000000000000000000$(lc "${SIGNER#0x}")
  RECENT=$("$CAST" logs --rpc-url "$LOGS_RPC" --address $L1_BRIDGE --from-block $(( HEAD - 4800 )) --to-block "$HEAD" \
    'ETHDepositInitiated(address,address,uint256,bytes)' "$TOPIC_FROM" --json 2>/dev/null || true)
  if ! N=$(echo "$RECENT" | jq -e 'length' 2>/dev/null); then
    unset DEPLOYER_PRIVATE_KEY; echo "refusing: could not check recent deposits on BSC via $LOGS_RPC (retry, set BSC_LOGS_RPC_URL, or FORCE_NEW_DEPOSIT=1)" >&2; exit 9
  fi
  if [[ "$N" != "0" ]]; then
    unset DEPLOYER_PRIVATE_KEY
    echo "refusing: recent deposit from $SIGNER found on BSC (tx $(echo "$RECENT" | jq -r '.[-1].transactionHash')). Run: $0 bsc --wait-only $SIGNER  (FORCE_NEW_DEPOSIT=1 to override)" >&2; exit 9
  fi
fi

BAL=$("$CAST" balance "$SIGNER" --rpc-url "$BSC")
GP=$("$CAST" gas-price --rpc-url "$BSC")
GAS=$("$CAST" estimate --from "$SIGNER" --value "$AMOUNT" $L1_BRIDGE "depositETH(uint32,bytes)" $MIN_GAS_LIMIT 0x --rpc-url "$BSC")
LEFT=$(( BAL - AMOUNT - GAS * GP * 2 ))
echo "signer BSC balance $BAL wei, amount $AMOUNT, gas $GAS at $GP wei (x2 margin), left after $LEFT wei"
(( LEFT >= FLOOR )) || { unset DEPLOYER_PRIVATE_KEY; echo "refusing: less than $FLOOR wei would remain on BSC" >&2; exit 4; }

LOG_DIR=$(mktemp -d)
export BRIDGE_AMOUNT_WEI=$AMOUNT MAINNET_CHAIN_ID=56
"$FORGE" script script/BridgeBnbToOpbnb.s.sol --rpc-url "$BSC" --legacy --broadcast --slow > "$LOG_DIR/bcast.log" 2>&1 \
  || { unset DEPLOYER_PRIVATE_KEY; tail -40 "$LOG_DIR/bcast.log" >&2; echo "broadcast failed; check bscscan for $SIGNER before rerunning" >&2; exit 6; }
unset DEPLOYER_PRIVATE_KEY MAINNET_CHAIN_ID
echo "BSC tx: $(jq -r '.transactions[0].hash' broadcast/BridgeBnbToOpbnb.s.sol/56/run-latest.json)"
wait_credit "$SIGNER" "$L2"
