#!/usr/bin/env bash
# HOMELAB-80: run one command with a short-lived OpenBao token for an AppRole.
#
#   openbao/with-approle.sh ROLE -- COMMAND [ARGS...]
#   openbao/with-approle.sh ansible -- ansible-playbook ansible/playbooks/openbao-canary.yaml
#
# Logs in as ROLE (credentials from pass, Phase 0.11), exports the token, address and CA to
# COMMAND only, both as VAULT_* and as the ANSIBLE_HASHI_VAULT_* names community.hashi_vault
# reads, and revokes the token when COMMAND exits. Logins work from VLAN 10 only.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"

[[ $# -ge 3 && "$2" == "--" ]] || die "usage: $0 ROLE -- COMMAND [ARGS...]"
ROLE="$1"
shift 2
[[ "$ROLE" =~ ^[a-z0-9-]+$ ]] || die "bad role name $ROLE"

ISSUED=0
revoke() {
  if [[ $ISSUED -eq 1 ]]; then
    bao token revoke -self >/dev/null 2>&1 || say "warning: revoking the $ROLE token failed; it expires within the hour"
    ISSUED=0
  fi
}
trap revoke EXIT

unset VAULT_TOKEN
find_reachable
VAULT_TOKEN="$(approle_token "$ROLE")"
export VAULT_TOKEN
ISSUED=1
export ANSIBLE_HASHI_VAULT_ADDR="$VAULT_ADDR" ANSIBLE_HASHI_VAULT_TOKEN="$VAULT_TOKEN" \
  ANSIBLE_HASHI_VAULT_CA_CERT="$VAULT_CACERT" ANSIBLE_HASHI_VAULT_AUTH_METHOD=token
# macOS: Python's HTTP client (hvac) reads the system proxy settings in a forked Ansible
# worker, which kills the worker ("A worker was found in a dead state"). Nothing this
# runs needs a proxy: OpenBao and the hosts are on the LAN.
export no_proxy='*' NO_PROXY='*'
say "openbao: logged in as the $ROLE AppRole"

rc=0
"$@" || rc=$?
revoke
exit $rc
