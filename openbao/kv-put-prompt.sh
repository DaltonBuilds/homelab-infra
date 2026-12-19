#!/usr/bin/env bash
# HOMELAB-125: store secrets that come from somewhere else (a vendor's dashboard) in
# OpenBao KV, typed or pasted at a prompt that doesn't echo.
#
#   openbao/kv-put-prompt.sh PATH FIELD [FIELD...]           # a new entry
#   openbao/kv-put-prompt.sh --patch PATH FIELD [FIELD...]   # add or replace fields
#   openbao/kv-put-prompt.sh k8s/homelab-prod/bigmvp-dev/clerk secret_key publishable_key
#   openbao/kv-put-prompt.sh --patch k8s/homelab-prod/bigmvp-dev/clerk webhook_secret
#
# Asks for each FIELD in turn and writes them all at once at secret/PATH, as JSON on SSH
# stdin to the active node. Without --patch, only if PATH doesn't exist yet (-cas=0). With
# --patch, PATH must exist; the named fields are added or replaced and the others kept.
# Generated secrets belong in kv-seed-random.sh instead, so nobody ever sees them.
#
# Needs the root token: run it from a plain terminal (no session recording, no AI-assisted
# shell), like kv-seed-random.sh. Values never appear on a command line or screen.
# Off the LAN, set OPENBAO_SSH_JUMP (see lib.sh).
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"
trap logout EXIT
KV_MOUNT="secret"

PATCH=0
if [[ "${1:-}" == --patch ]]; then
  PATCH=1
  shift
fi
[[ $# -ge 2 ]] || die "usage: $0 [--patch] PATH FIELD [FIELD...]"
KV_PATH="$1"
shift
FIELDS=("$@")
[[ "$KV_PATH" =~ ^[a-z0-9-]+(/[a-z0-9-]+)+$ ]] || die "bad path $KV_PATH (for example k8s/homelab-prod/bigmvp-dev/clerk)"
for f in "${FIELDS[@]}"; do
  [[ "$f" =~ ^[a-z0-9_]+$ ]] || die "bad field name $f"
done
TTY="${OPENBAO_TTY:-/dev/tty}"   # overridable for tests
[[ -r "$TTY" ]] || die "needs a terminal to prompt on"

# Read every value before touching OpenBao, so a mistyped run changes nothing.
# Each goes into an exported V_<n>, which jq reads from its environment, not its arguments.
exec 3<"$TTY"
filter=""
for i in "${!FIELDS[@]}"; do
  f="${FIELDS[$i]}"
  printf '%s for %s/%s: ' "$f" "$KV_MOUNT" "$KV_PATH" >&2
  IFS= read -rs value <&3
  printf '\n' >&2
  [[ -n "$value" ]] || die "$f is empty; nothing written"
  export "V_$i=$value"
  filter+="${filter:+, }\"$f\": env.V_$i"
done
unset value
exec 3<&-

find_active
login

exists=0
bao_ kv metadata get -mount="$KV_MOUNT" "$KV_PATH" >/dev/null 2>&1 && exists=1
if [[ $PATCH -eq 0 && $exists -eq 1 ]]; then
  die "$KV_MOUNT/$KV_PATH exists; left as is (use --patch to add or replace fields)"
fi
if [[ $PATCH -eq 1 && $exists -eq 0 ]]; then
  die "$KV_MOUNT/$KV_PATH doesn't exist; create it first, without --patch"
fi

if [[ $PATCH -eq 1 ]]; then
  jq -n "{$filter}" | bao_ kv patch -mount="$KV_MOUNT" "$KV_PATH" - >/dev/null \
    || die "patching $KV_MOUNT/$KV_PATH failed"
else
  jq -n "{$filter}" | bao_ kv put -mount="$KV_MOUNT" -cas=0 "$KV_PATH" - >/dev/null \
    || die "writing $KV_MOUNT/$KV_PATH failed"
fi
for i in "${!FIELDS[@]}"; do
  unset "V_$i"
done

# Read back lengths only.
stored="$(bao_ kv get -mount="$KV_MOUNT" -format=json "$KV_PATH" \
  | jq -r '.data.data | to_entries[] | "\(.key): \(.value | length) characters"')" \
  || die "reading $KV_MOUNT/$KV_PATH back failed"
for f in "${FIELDS[@]}"; do
  grep -q "^$f: " <<<"$stored" || die "$f is missing from $KV_MOUNT/$KV_PATH after the write"
done
say "wrote   $KV_MOUNT/$KV_PATH (not shown)"
say "$stored"
