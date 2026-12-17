#!/usr/bin/env bash
# HOMELAB-93: seed a generated secret into OpenBao KV once, without anyone seeing it.
#
#   openbao/kv-seed-random.sh PATH FIELD [FORMAT]
#   openbao/kv-seed-random.sh ansible/rke2/homelab-prod token    # the RKE2 join token
#   openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/jwt-secret value base64url
#
# Writes FIELD at secret/PATH as 32 random bytes from the workstation's openssl, piped over
# SSH stdin to the active node. FORMAT is hex (64 characters, the default) or base64url
# (43 characters, unpadded: what Forgejo's JWT secrets must be). Only if PATH doesn't exist yet (-cas=0):
# a secret a running system already uses (a cluster's join token) is never replaced. To
# rotate one, follow that system's procedure and delete the old entry by hand first.
#
# Needs the root token: run it from a plain terminal (no session recording, no AI-assisted
# shell), like openbao-auth.sh apply. The value never appears on a command line or screen.
# Off the LAN, set OPENBAO_SSH_JUMP (see lib.sh).
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"
trap logout EXIT
KV_MOUNT="secret"

[[ $# -eq 2 || $# -eq 3 ]] || die "usage: $0 PATH FIELD [hex|base64url]"
KV_PATH="$1"
FIELD="$2"
FORMAT="${3:-hex}"
case "$FORMAT" in
  hex) LENGTH=64 ;;
  base64url) LENGTH=43 ;;
  *) die "bad format $FORMAT (hex or base64url)" ;;
esac
[[ "$KV_PATH" =~ ^[a-z0-9-]+(/[a-z0-9-]+)+$ ]] || die "bad path $KV_PATH (for example ansible/rke2/homelab-prod)"
[[ "$FIELD" =~ ^[a-z0-9_]+$ ]] || die "bad field name $FIELD"

find_active
login

if bao_ kv metadata get -mount="$KV_MOUNT" "$KV_PATH" >/dev/null 2>&1; then
  say "ok      $KV_MOUNT/$KV_PATH exists; left as is"
  exit 0
fi

random_value() {
  if [[ "$FORMAT" == hex ]]; then
    openssl rand -hex 32
  else
    openssl rand -base64 32 | tr '+/' '-_'
  fi | tr -d '=\n'
}

random_value \
  | bao_ kv put -mount="$KV_MOUNT" -cas=0 "$KV_PATH" "$FIELD=-" >/dev/null \
  || die "writing $KV_MOUNT/$KV_PATH failed"
len="$(bao_ kv get -mount="$KV_MOUNT" -field="$FIELD" "$KV_PATH" | tr -d '\n' | wc -c | tr -d ' ')"
[[ "$len" -eq "$LENGTH" ]] || die "$KV_MOUNT/$KV_PATH $FIELD has $len characters after the write, not $LENGTH"
say "wrote   $KV_MOUNT/$KV_PATH ($FIELD: $LENGTH $FORMAT characters, not shown)"
