#!/usr/bin/env bash
# Appoint the factory's pool creator: the key allowed to call
# `create_pool_for`, which opens a pool for a named founder.
#
# Owner-gated. The role is ZERO on a fresh factory and zero means disabled, so
# this is the step that lets the app's automation open pools at all. Passing a
# zero address switches the role back off.
#
# This is the one key meant to live on a server. It cannot draw, repay or run
# a pool, not even the ones it opened, and it holds no fee, class, pause or
# allowlist authority. Rotating it is cheap and should happen on any suspicion
# of a leak.
#
# Deliberately NOT a deploy step, for the same reason as the compliance
# officer: it is a live operational key and assigning it is a decision.
set -euo pipefail

# shellcheck source=scripts/lib/starknet.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/starknet.sh"

die() { echo "error: $*" >&2; exit 1; }

FACTORY=""; CREATOR=""; ACCOUNT="${SNCAST_ACCOUNT:-roca-deployer}"; DRY_RUN=0; CHECK=0

usage() {
  cat <<'USAGE'
usage:
  set-pool-creator.sh --factory 0x… --creator 0x…   assign the role (0x0 disables it)
  set-pool-creator.sh --factory 0x… --check         read who holds it

options:
  --account NAME   sncast account (default: roca-deployer, or $SNCAST_ACCOUNT)
  --dry-run        print the call without sending it

env:
  STARKNET_RPC_URL   optional; must be WRITE-capable. Unset it to use
                     sncast's mainnet default, which accepts writes.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --factory) FACTORY="${2:-}"; shift 2 ;;
    --creator) CREATOR="${2:-}"; shift 2 ;;
    --account) ACCOUNT="${2:-}"; shift 2 ;;
    --check)   CHECK=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -n "$FACTORY" ]] || die "--factory is required"

is_felt() { [[ "$1" =~ ^0x[0-9a-fA-F]{1,64}$ ]]; }
is_felt "$FACTORY" || die "--factory is not a felt: $FACTORY"

sn_set_target

read_creator() {
  sncast --account "$ACCOUNT" call "${TARGET[@]}" \
    --contract-address "$FACTORY" --function get_pool_creator 2>&1
}

# The felt as a bare lowercase hex string, for comparison. Padding differs
# between what the caller types and what the node renders, so the addresses
# are normalised rather than string-matched.
creator_felt() {
  local out
  out="$(read_creator)" || return 1
  sed -n 's/.*ContractAddress(\(0x[0-9a-fA-F]*\)).*/\1/p' <<<"$out" | head -1
}

norm() { python3 -c "import sys; print(hex(int(sys.argv[1],16)))" "$1" 2>/dev/null; }

if [[ "$CHECK" == "1" ]]; then
  echo "==> get_pool_creator($FACTORY)"
  read_creator | grep -E "Response:" || die "read failed"
  exit 0
fi

[[ -n "$CREATOR" ]] || die "--creator is required (or pass --check)"
is_felt "$CREATOR" || die "--creator is not a felt: $CREATOR"
# Zero is legal here and means "switch the role off". Say so before signing,
# because it is the opposite of what the compliance script does with zero.
if [[ "$CREATOR" =~ ^0x0*$ ]]; then
  echo "note: --creator is zero: this DISABLES create_pool_for" >&2
fi

echo "==> current creator"
read_creator | grep -E "Response:" || echo "    (could not read)"
echo
echo "==> new creator: $CREATOR"
echo "    signing with account: $ACCOUNT (must be the factory OWNER)"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "dry run: nothing sent."
  echo "would: invoke set_pool_creator($CREATOR) on $FACTORY"
  exit 0
fi

# Before spending a signature: an endpoint that serves views happily and
# refuses writes fails AFTER this point and reads as a transaction error.
require_write_rpc

if ! sn_invoke --account "$ACCOUNT" invoke "${TARGET[@]}" \
       --contract-address "$FACTORY" --function set_pool_creator \
       --calldata "$CREATOR"; then
  # The failure worth naming: the wrong signer, which surfaces as an opaque
  # revert otherwise.
  die "invoke failed (if it mentions Ownable, this account is not the owner)"
fi

# Confirm against the chain rather than trusting the invoke's own output. The
# transaction can land and still not do what you meant if the wrong factory was
# passed, and sncast can report success for a write that never happened, which
# is exactly what this comparison catches.
echo
echo "==> verifying"
sleep 5
got="$(creator_felt || true)"
if [[ -z "$got" ]]; then
  die "could not read the creator back; re-run with --check in a moment"
fi
if [[ "$(norm "$got")" != "$(norm "$CREATOR")" ]]; then
  echo "    on chain: $got" >&2
  echo "    expected: $CREATOR" >&2
  die "the creator did NOT change: the transaction did not take effect"
fi
echo "    confirmed: $got"
