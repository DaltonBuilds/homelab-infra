#!/usr/bin/env bash
# HOMELAB-78: the Proxmox identity OpenTofu uses, and its API token in OpenBao KV.
#
#   tofu/proxmox-token.sh status   read-only: pool, roles, user, ACLs and token on the cluster
#   tofu/proxmox-token.sh apply    create or correct the pool, roles, user and ACLs; issue the
#                                  token if it doesn't exist and store it in secret/terraform/proxmox
#   tofu/proxmox-token.sh rotate   delete the token, issue a new one, store it
#   tofu/proxmox-token.sh check    from the workstation (VLAN 10): read the token as the terraform
#                                  AppRole and prove what it can and can't do on the Proxmox API
#
# Least privilege by pool. tofu@pve has VM rights only on /pool/tofu, and OpenTofu creates its
# guests in that pool. Guests outside it (bgp-01/02, ts-router-01, ts-exit-01, vault-01..03)
# are invisible to the token. Storage rights: allocate on local-lvm and on pve-07's local-zfs
# (agents-01), read on local (the staged cloud image is imported from local:import/).
# No Sys.Modify, no SSH, no root.
#
# apply and rotate use root on a PVE node (SSH, as Ansible does) and the OpenBao root token.
# Run them from a plain terminal. The token value goes from pveum on the node, through this
# shell, to `bao kv put` on the active OpenBao node over SSH stdin; it's never shown.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"
trap logout EXIT

PVE_NODE="${PVE_NODE:-192.168.40.50}"   # any cluster member: the access config is cluster-wide
PVE_SSH="${PVE_SSH:-ssh}"               # overridable for tests
PVE_ENDPOINT="${PVE_ENDPOINT:-https://192.168.40.50:8006/}"
# The cluster's own CA (public; /etc/pve/pve-root-ca.pem). The provider can't be given a CA
# file, so the workstation trusts this in its login keychain (README, OpenTofu).
PVE_CA="${PVE_CA:-$ROOT_DIR/pki/pve-root-ca.crt}"
PVE_USER="tofu@pve"
PVE_TOKEN_NAME="provisioner"
PVE_TOKEN_ID="$PVE_USER!$PVE_TOKEN_NAME"
PVE_POOL="tofu"
KV_PATH="terraform/proxmox"

# Role name, privileges, and the paths it's granted on. Built-in roles where one fits exactly.
ROLE_VM="TofuVM"
ROLE_VM_PRIVS="Pool.Audit,VM.Allocate,VM.Audit,VM.Clone,VM.Config.CDROM,VM.Config.CPU,VM.Config.Cloudinit,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.GuestAgent.Audit,VM.PowerMgmt"
ROLE_READ="TofuRead"
ROLE_READ_PRIVS="Datastore.Audit,Sys.Audit"
# path role
ACLS="/pool/$PVE_POOL $ROLE_VM
/storage/local-lvm PVEDatastoreUser
/storage/local-zfs PVEDatastoreUser
/storage/local $ROLE_READ
/nodes $ROLE_READ
/sdn/zones/localnetwork/vmbr0 PVESDNUser"

on_pve() {
  # shellcheck disable=SC2029  # expanding on the client side is the point
  "$PVE_SSH" "root@$PVE_NODE" "$(printf '%q ' "$@")"
}

# --- cluster side -------------------------------------------------------------------------

token_exists() {
  on_pve pveum user token list "$PVE_USER" --output-format json 2>/dev/null \
    | jq -e --arg t "$PVE_TOKEN_NAME" 'any(.[]; .tokenid == $t)' >/dev/null
}

ensure_identity() {
  local roles path role
  if on_pve pvesh get "/pools/$PVE_POOL" --output-format json >/dev/null 2>&1; then
    say "ok      pool $PVE_POOL"
  else
    on_pve pveum pool add "$PVE_POOL" --comment "Guests managed by OpenTofu (homelab-infra tofu/)" >/dev/null
    say "created pool $PVE_POOL"
  fi

  roles="$(on_pve pveum role list --output-format json)"
  for role in "$ROLE_VM:$ROLE_VM_PRIVS" "$ROLE_READ:$ROLE_READ_PRIVS"; do
    if jq -e --arg r "${role%%:*}" 'any(.[]; .roleid == $r)' >/dev/null <<<"$roles"; then
      # modify without --append replaces the list, so drift is corrected.
      on_pve pveum role modify "${role%%:*}" --privs "${role#*:}" >/dev/null
      say "ok      role ${role%%:*}"
    else
      on_pve pveum role add "${role%%:*}" --privs "${role#*:}" >/dev/null
      say "created role ${role%%:*}"
    fi
  done

  if on_pve pveum user list --output-format json | jq -e --arg u "$PVE_USER" 'any(.[]; .userid == $u)' >/dev/null; then
    say "ok      user $PVE_USER"
  else
    # No password: the user can't log in to the UI; only its token works.
    on_pve pveum user add "$PVE_USER" --comment "OpenTofu (homelab-infra tofu/); token only" >/dev/null
    say "created user $PVE_USER"
  fi

  while read -r path role; do
    on_pve pveum acl modify "$path" --users "$PVE_USER" --roles "$role" --propagate 1 </dev/null >/dev/null
    say "ok      acl $path $role"
  done <<<"$ACLS"
  remove_stray_acls
}

# Any ACL for the user that ACLS doesn't list is removed, so the grants stay exactly these.
remove_stray_acls() {
  local want stray path role
  want="$(printf '%s\n' "$ACLS" | jq -Rn '[inputs | split(" ") | {path: .[0], roleid: .[1]}]')"
  stray="$(on_pve pveum acl list --output-format json | jq -r --arg u "$PVE_USER" --argjson w "$want" '
    .[] | select(.type == "user" and .ugid == $u)
        | select(({path, roleid}) as $a | ($w | index($a)) == null) | "\(.path) \(.roleid)"')"
  [[ -n "$stray" ]] || return 0
  while read -r path role; do
    on_pve pveum acl delete "$path" --users "$PVE_USER" --roles "$role" </dev/null >/dev/null
    say "removed stray acl $path $role"
  done <<<"$stray"
}

# Issue the token and store it in KV. privsep 0: the token has exactly the user's rights,
# and the user exists only for it. On a failed store the new token is deleted again.
issue_and_store() {
  local json
  json="$(on_pve pveum user token add "$PVE_USER" "$PVE_TOKEN_NAME" --privsep 0 \
    --comment "OpenTofu; value in OpenBao secret/$KV_PATH" --output-format json)" \
    || die "issuing $PVE_TOKEN_ID failed"
  if ! printf '%s' "$json" \
    | jq --arg e "$PVE_ENDPOINT" '{endpoint: $e, token_id: .["full-tokenid"], api_token: (.["full-tokenid"] + "=" + .value)}' \
    | bao_ kv put -mount=secret "$KV_PATH" - >/dev/null; then
    json=""
    on_pve pveum user token remove "$PVE_USER" "$PVE_TOKEN_NAME" >/dev/null || say "warning: remove $PVE_TOKEN_ID by hand"
    die "storing the token in secret/$KV_PATH failed; the new token was removed"
  fi
  json=""
  [[ "$(bao_ kv get -mount=secret -field=token_id "$KV_PATH")" == "$PVE_TOKEN_ID" ]] \
    || die "secret/$KV_PATH doesn't name $PVE_TOKEN_ID after the write"
  say "issued  $PVE_TOKEN_ID; stored in secret/$KV_PATH (endpoint $PVE_ENDPOINT)"
}

kv_names_token() {
  [[ "$(bao_ kv get -mount=secret -field=token_id "$KV_PATH" 2>/dev/null)" == "$PVE_TOKEN_ID" ]]
}

apply() {
  ensure_identity
  find_active
  login
  if ! token_exists; then
    issue_and_store
  elif kv_names_token; then
    say "ok      token $PVE_TOKEN_ID, stored in secret/$KV_PATH"
  else
    die "$PVE_TOKEN_ID exists but secret/$KV_PATH doesn't hold it; its value can't be read back, so run rotate"
  fi
  logout
  say ""
  say "next: tofu/proxmox-token.sh check"
}

rotate() {
  ensure_identity
  find_active
  login
  if token_exists; then
    on_pve pveum user token remove "$PVE_USER" "$PVE_TOKEN_NAME" >/dev/null
    say "removed $PVE_TOKEN_ID"
  fi
  issue_and_store
  logout
}

status() {
  say "pool:   $(on_pve pvesh get "/pools/$PVE_POOL" --output-format json 2>/dev/null | jq -c '[.members[]?.id]' || echo absent)"
  on_pve pveum role list --output-format json \
    | jq -r --arg a "$ROLE_VM" --arg b "$ROLE_READ" '.[] | select(.roleid == $a or .roleid == $b) | "role:   \(.roleid) \(.privs)"' >&2
  say "user:   $(on_pve pveum user list --output-format json | jq -r --arg u "$PVE_USER" 'if any(.[]; .userid == $u) then $u else "absent" end')"
  on_pve pveum acl list --output-format json \
    | jq -r --arg u "$PVE_USER" '.[] | select(.ugid == $u) | "acl:    \(.path) \(.roleid) propagate=\(.propagate)"' >&2
  if on_pve pveum user list --output-format json | jq -e --arg u "$PVE_USER" 'any(.[]; .userid == $u)' >/dev/null && token_exists; then
    say "token:  $PVE_TOKEN_ID"
  else
    say "token:  absent"
  fi
}

# --- workstation side ---------------------------------------------------------------------

# GET a Proxmox API path with the token. The Authorization header goes to curl on stdin
# (-H @-), so the token is never an argument. Prints "<http code> <body>".
pve_get() {
  local path="$1"
  printf 'Authorization: PVEAPIToken=%s\n' "$PVE_API_TOKEN" \
    | curl -s --cacert "$PVE_CA" -H @- -w '\n%{http_code}' "${PVE_ENDPOINT%/}/api2/json$path"
}

check() {
  local token kv perms code body want
  [[ -f "$PVE_CA" ]] || die "$PVE_CA not found"
  unset VAULT_TOKEN
  find_reachable
  token="$(approle_token terraform)"
  kv="$(VAULT_TOKEN="$token" bao kv get -mount=secret -format=json "$KV_PATH")" || {
    VAULT_TOKEN="$token" bao token revoke -self >/dev/null 2>&1 || true
    die "the terraform AppRole can't read secret/$KV_PATH (run apply)"
  }
  VAULT_TOKEN="$token" bao token revoke -self >/dev/null 2>&1 || say "warning: revoking the test token failed; it expires within the hour"
  token=""
  PVE_API_TOKEN="$(printf '%s' "$kv" | jq -r '.data.data.api_token')"
  [[ "$(printf '%s' "$kv" | jq -r '.data.data.token_id')" == "$PVE_TOKEN_ID" ]] || die "secret/$KV_PATH doesn't name $PVE_TOKEN_ID"
  [[ "$(printf '%s' "$kv" | jq -r '.data.data.endpoint')" == "$PVE_ENDPOINT" ]] || die "secret/$KV_PATH has a different endpoint"
  kv=""
  say "ok      the terraform AppRole reads secret/$KV_PATH ($PVE_TOKEN_ID, $PVE_ENDPOINT)"

  # The token's effective rights, per path. Exactly the ACLs above, nothing else.
  body="$(pve_get /access/permissions)"; code="${body##*$'\n'}"; body="${body%$'\n'*}"
  [[ "$code" == 200 ]] || die "GET /access/permissions returned $code (is $PVE_CA trusted and the endpoint right?)"
  perms="$(jq -c '.data | with_entries(.value |= (keys | sort)) | with_entries(select(.value != []))' <<<"$body")"
  want="$(jq -cn \
    --arg vm "$ROLE_VM_PRIVS" --arg read "$ROLE_READ_PRIVS" --arg pool "/pool/$PVE_POOL" '{
      ($pool): ($vm | split(",") | sort),
      "/storage/local-lvm": ["Datastore.AllocateSpace", "Datastore.Audit"],
      "/storage/local-zfs": ["Datastore.AllocateSpace", "Datastore.Audit"],
      "/storage/local": ($read | split(",") | sort),
      "/nodes": ($read | split(",") | sort),
      "/sdn/zones/localnetwork/vmbr0": ["SDN.Audit", "SDN.Use"]}')"
  # Pool members appear under /vms/<id> with the pool's rights; anything else is a finding.
  jq -e --argjson w "$want" --arg pool "/pool/$PVE_POOL" '
    (to_entries | map(select(.key | startswith("/vms/") | not)) | from_entries) as $p
    | ($w | keys) as $k
    | ([$k[] | select($p[.] != $w[.])] | length == 0)
      and ([$p | keys[] | select(. as $x | $k | index($x) | not)] | length == 0)
      and ([to_entries[] | select(.key | startswith("/vms/")) | .value] | all(. == $w[$pool]))' >/dev/null <<<"$perms" \
    || die "the token's rights differ from what apply grants: $perms"
  say "ok      rights exactly: VM on /pool/$PVE_POOL; allocate on local-lvm and local-zfs; read on local and /nodes; SDN.Use on vmbr0"

  # Guests outside the pool are invisible, and their config is refused.
  body="$(pve_get '/cluster/resources?type=vm')"; code="${body##*$'\n'}"; body="${body%$'\n'*}"
  [[ "$code" == 200 ]] || die "GET /cluster/resources returned $code"
  jq -e --arg p "$PVE_POOL" '[.data[] | select(.pool != $p)] | length == 0' >/dev/null <<<"$body" \
    || die "the token sees guests outside pool $PVE_POOL: $(jq -c '[.data[] | .name]' <<<"$body")"
  body="$(pve_get /nodes/pve-01/qemu/120/config)"; code="${body##*$'\n'}"
  [[ "$code" == 403 ]] || die "GET vault-01's config returned $code; it must be 403"
  say "ok      sees $(jq '.data | length' <<<"$(pve_get '/cluster/resources?type=vm' | sed '$d')") guest(s), all in pool $PVE_POOL; vault-01's config is refused (403)"
  PVE_API_TOKEN=""
}

case "${1:-}" in
  status) status ;;
  apply) apply ;;
  rotate) rotate ;;
  check) check ;;
  *) die "usage: $0 status|apply|rotate|check" ;;
esac
