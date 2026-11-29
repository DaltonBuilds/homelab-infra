#!/usr/bin/env bash
# HOMELAB-77/78: run OpenTofu in one environment with its secrets supplied at run time.
#
#   tofu/tofu.sh passphrase-init       create the state encryption passphrase in pass (once)
#   tofu/tofu.sh ENV ARGS...           run `tofu ARGS...` in tofu/environments/ENV
#
# Every run gets the state passphrase from pass as TF_VAR_state_passphrase. Commands that
# reach the providers (plan, apply, destroy, import, refresh, console) also get a token
# from the terraform AppRole (pass, Phase 0.11): it's exported to tofu only, and revoked
# when tofu exits. Logins work only from VLAN 10 (openbao/openbao-auth.sh APPROLE_CIDRS).
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_DIR="$ROOT_DIR/tofu/environments"
OPENBAO_NODES="${OPENBAO_NODES:-192.168.40.20 192.168.40.21 192.168.40.22}"
OPENBAO_PASS="${OPENBAO_PASS:-pass}"   # overridable for tests
PASSPHRASE_ENTRY="homelab/tofu/state-passphrase"
ROLE_ID_ENTRY="homelab/vault/terraform-role-id"
SECRET_ID_ENTRY="homelab/vault/terraform-secret-id"
export VAULT_CACERT="${VAULT_CACERT:-$ROOT_DIR/pki/homelab-root-ca.crt}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
pass_() { "$OPENBAO_PASS" "$@"; }

passphrase_init() {
  if pass_ ls "$PASSPHRASE_ENTRY" >/dev/null 2>&1; then
    die "pass $PASSPHRASE_ENTRY already exists; replacing it would make existing state unreadable"
  fi
  # 48 random bytes, base64: 64 characters. Straight into pass, never shown.
  openssl rand -base64 48 | tr -d '\n' | { cat; echo; } | pass_ insert -m "$PASSPHRASE_ENTRY" >/dev/null
  [[ "$(pass_ show "$PASSPHRASE_ENTRY" | head -n 1 | wc -c | tr -d ' ')" -ge 33 ]] \
    || die "pass $PASSPHRASE_ENTRY wasn't written"
  say "stored  pass $PASSPHRASE_ENTRY (back up the password store; without it the state can't be read)"
}

VAULT_TOKEN_ISSUED=0
revoke() {
  if [[ $VAULT_TOKEN_ISSUED -eq 1 ]]; then
    bao token revoke -self >/dev/null 2>&1 || say "warning: revoking the OpenTofu token failed; it expires within the hour"
    VAULT_TOKEN_ISSUED=0
  fi
}
trap revoke EXIT

# Any node answers: a standby forwards the login to the active node.
vault_login() {
  local n
  unset VAULT_ADDR
  for n in $OPENBAO_NODES; do
    if curl -s -o /dev/null --cacert "$VAULT_CACERT" "https://$n:8200/v1/sys/health"; then
      export VAULT_ADDR="https://$n:8200"
      break
    fi
  done
  [[ -n "${VAULT_ADDR:-}" ]] || die "no OpenBao node answers over TLS from here; run on VLAN 10"
  if ! pass_ ls "$ROLE_ID_ENTRY" >/dev/null 2>&1 || ! pass_ ls "$SECRET_ID_ENTRY" >/dev/null 2>&1; then
    die "pass has no terraform AppRole credentials; run openbao/openbao-auth.sh credentials terraform"
  fi
  # The login body is built from stdin, so neither ID becomes an argument.
  VAULT_TOKEN="$({ pass_ show "$ROLE_ID_ENTRY" | head -n 1; pass_ show "$SECRET_ID_ENTRY" | head -n 1; } \
    | jq -Rn '[inputs] | {role_id: .[0], secret_id: .[1]}' \
    | bao write -format=json auth/approle/login - | jq -r '.auth.client_token // empty')" \
    || die "AppRole login failed (outside 192.168.10.0/24?)"
  [[ -n "$VAULT_TOKEN" ]] || die "AppRole login returned no token"
  export VAULT_TOKEN
  VAULT_TOKEN_ISSUED=1
  say "openbao: logged in as the terraform AppRole at $VAULT_ADDR"
}

run() {
  local env="$1" rc=0
  shift
  [[ "$env" =~ ^[a-z0-9-]+$ && -d "$ENV_DIR/$env" ]] || die "no environment $env in tofu/environments"
  [[ $# -gt 0 ]] || die "usage: $0 $env <tofu command> [args...]"
  pass_ ls "$PASSPHRASE_ENTRY" >/dev/null 2>&1 || die "pass $PASSPHRASE_ENTRY not found; run $0 passphrase-init"
  TF_VAR_state_passphrase="$(pass_ show "$PASSPHRASE_ENTRY" | head -n 1)"
  export TF_VAR_state_passphrase
  unset VAULT_TOKEN
  case "$1" in
    plan | apply | destroy | import | refresh | console) vault_login ;;
  esac
  tofu -chdir="$ENV_DIR/$env" "$@" || rc=$?
  revoke
  return $rc
}

case "${1:-}" in
  passphrase-init) passphrase_init ;;
  "" | -h | --help) die "usage: $0 passphrase-init | $0 ENV <tofu command> [args...]" ;;
  *) run "$@" ;;
esac
