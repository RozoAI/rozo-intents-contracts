# shellcheck shell=bash
# Shared deployer-key loading for the one-shot wrappers. Sourced (it is our own file), never executed.
# Sources, in order of precedence:
#   1. DEPLOYER_PRIVATE_KEY already in the environment
#   2. DEPLOYER_KEY_FILE + DEPLOYER_KEY_NAME: ONE line NAME=value read from a dotenv-style file (the file is never
#      sourced; only that line is extracted, quotes stripped)
#   3. macOS login Keychain, service ai.rozo.forwarder-v2-deployer, account D2
# The value is never printed and never placed in argv. After loading, the derived address is printed and, when
# EXPECTED_DEPLOYER is set, must equal it.

load_deployer_key() {
  if [[ -z "${DEPLOYER_PRIVATE_KEY:-}" ]]; then
    if [[ -n "${DEPLOYER_KEY_FILE:-}" ]]; then
      local file=${DEPLOYER_KEY_FILE/#\~/$HOME}
      : "${DEPLOYER_KEY_NAME:?DEPLOYER_KEY_NAME must be set together with DEPLOYER_KEY_FILE}"
      [[ "$DEPLOYER_KEY_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "refusing: bad DEPLOYER_KEY_NAME" >&2; return 4; }
      [[ -r "$file" ]] || { echo "refusing: DEPLOYER_KEY_FILE not readable: $file" >&2; return 4; }
      local n
      n=$(grep -c "^${DEPLOYER_KEY_NAME}=" "$file" || true)
      [[ "$n" == "1" ]] || { echo "refusing: expected exactly one ${DEPLOYER_KEY_NAME}= line in $file, found $n" >&2; return 4; }
      DEPLOYER_PRIVATE_KEY=$(grep "^${DEPLOYER_KEY_NAME}=" "$file" | cut -d= -f2-)
    else
      DEPLOYER_PRIVATE_KEY=$(security find-generic-password -s ai.rozo.forwarder-v2-deployer -a D2 -w)
    fi
  fi
  # Normalise: strip whitespace and quotes, add 0x if bare hex, check shape.
  DEPLOYER_PRIVATE_KEY=$(printf %s "$DEPLOYER_PRIVATE_KEY" | tr -d "[:space:]\"'")
  case "$DEPLOYER_PRIVATE_KEY" in 0x*) ;; *) DEPLOYER_PRIVATE_KEY="0x$DEPLOYER_PRIVATE_KEY" ;; esac
  if [[ ! "$DEPLOYER_PRIVATE_KEY" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    unset DEPLOYER_PRIVATE_KEY; echo "refusing: deployer key is not a 32-byte hex key" >&2; return 4
  fi
  export DEPLOYER_PRIVATE_KEY

  local out
  out=$("${FORGE:-arc-forge}" script script/WhoAmI.s.sol 2>&1) || { echo "refusing: could not derive the deployer address" >&2; return 4; }
  SIGNER=$(printf %s "$out" | sed -n 's/^ *deployer-address  *\(0x[0-9a-fA-F]\{40\}\).*/\1/p' | head -1)
  [[ -n "$SIGNER" ]] || { echo "refusing: could not derive the deployer address" >&2; return 4; }
  echo "signer: $SIGNER"
  if [[ -n "${EXPECTED_DEPLOYER:-}" ]] && [[ "$(echo "$SIGNER" | tr 'A-F' 'a-f')" != "$(echo "$EXPECTED_DEPLOYER" | tr 'A-F' 'a-f')" ]]; then
    unset DEPLOYER_PRIVATE_KEY; echo "refusing: key belongs to $SIGNER, EXPECTED_DEPLOYER is $EXPECTED_DEPLOYER" >&2; return 4
  fi
  export SIGNER
}
