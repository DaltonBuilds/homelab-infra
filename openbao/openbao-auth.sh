#!/usr/bin/env bash
# HOMELAB-65/66: AppRole auth for OpenTofu and Ansible, and KV v2 at secret/ (Phase 0.11),
# with the credentials kept in pass (Phase 0.12).
#
#   openbao/openbao-auth.sh apply               KV v2 at secret/, both policies, the AppRole mount
#                                               and roles, one canary per prefix, and the
#                                               snapshot-agent policy and role; then report them
#   openbao/openbao-auth.sh credentials ROLE..  issue a secret_id for each role and store it with
#                                               the role_id in pass; older secret_ids are destroyed
#   openbao/openbao-auth.sh check [ROLE..]      from the workstation: log in with each AppRole from
#                                               pass and prove its token's scope; then prove that
#                                               a login from outside the bound CIDRs is refused
#   openbao/openbao-auth.sh snapshot-credentials [NODE..]
#                                               HOMELAB-96: issue each vault node its own
#                                               snapshot-agent secret_id, bound to that node's
#                                               address, and write it to the node; prove it logs
#                                               in from there only; older ones are destroyed
#
# apply, credentials and snapshot-credentials need the root token. Run them from a plain terminal (no session
# recording, no AI-assisted shell). As in pki/openbao-pki.sh, every root operation runs over
# SSH against the active node's localhost, and the root token goes from pass into the node's
# token helper unseen and is removed on exit. check needs no root token; it runs on the LAN,
# from an address inside the bound CIDRs (VLAN 10).
#
# Secrets never appear on a command line, in a here-string (bash 3.2 writes those to a
# temporary file) or on the terminal. role_id and secret_id are treated alike.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"
trap logout EXIT
POLICY_DIR="$ROOT_DIR/openbao/policies"
# Where an AppRole may log in from. Tailscale can't reach 8200 (tailscale/policy.hujson denies
# it, and subnet routes are SNATed to ts-router-01), so the workstation's VLAN only.
APPROLE_CIDRS="${APPROLE_CIDRS:-192.168.10.0/24}"
KV_MOUNT="secret"
ROLES="terraform ansible"

# Each role's policy and KV prefix. The policy names follow the build guide.
role_policy() {
  case "$1" in
    terraform) echo terraform-provisioner ;;
    ansible) echo ansible-orchestrator ;;
    *) die "unknown role $1 (expected: $ROLES)" ;;
  esac
}
role_prefix() { role_policy "$1" >/dev/null; echo "$1"; }
role_id_entry() { echo "homelab/vault/$1-role-id"; }
secret_id_entry() { echo "homelab/vault/$1-secret-id"; }

# --- apply -------------------------------------------------------------------------------

ensure_kv() {
  local mounts
  mounts="$(bao_ secrets list -format=json)"
  if jq -e --arg m "$KV_MOUNT/" 'has($m)' >/dev/null <<<"$mounts"; then
    jq -e --arg m "$KV_MOUNT/" '.[$m].type == "kv" and .[$m].options.version == "2"' >/dev/null <<<"$mounts" \
      || die "$KV_MOUNT/ is mounted but isn't KV version 2; inspect it by hand"
    say "ok      $KV_MOUNT/ (KV v2)"
  else
    say "enabling $KV_MOUNT/ (KV v2)"
    bao_ secrets enable -path="$KV_MOUNT" -version=2 kv >/dev/null
  fi
}

write_policies() {
  local r p
  for r in $ROLES; do
    p="$(role_policy "$r")"
    [[ -f "$POLICY_DIR/$p.hcl" ]] || die "$POLICY_DIR/$p.hcl not found"
    bao_ policy write "$p" - <"$POLICY_DIR/$p.hcl" >/dev/null
    say "ok      policy $p (from openbao/policies/$p.hcl)"
  done
}

ensure_approle() {
  if bao_ auth list -format=json | jq -e 'has("approle/")' >/dev/null; then
    say "ok      auth approle/"
  else
    say "enabling auth approle/"
    bao_ auth enable approle >/dev/null
  fi
}

# Workstation automation: tokens live an hour (four with renewal). The secret_id doesn't
# expire, but it and its tokens work only from APPROLE_CIDRS, and credentials keeps one alive.
write_roles() {
  local r
  for r in $ROLES; do
    bao_ write "auth/approle/role/$r" token_policies="$(role_policy "$r")" token_type=service \
      token_ttl=1h token_max_ttl=4h token_num_uses=0 \
      secret_id_ttl=0 secret_id_num_uses=0 bind_secret_id=true \
      secret_id_bound_cidrs="$APPROLE_CIDRS" token_bound_cidrs="$APPROLE_CIDRS" >/dev/null
    say "ok      role approle/$r"
  done
}

# A canary per prefix: not a secret, it only shows what a token can read. Written once.
write_canaries() {
  local r
  for r in $ROLES; do
    if bao_ kv get -mount="$KV_MOUNT" "$(role_prefix "$r")/canary" >/dev/null 2>&1; then
      say "ok      canary $KV_MOUNT/$(role_prefix "$r")/canary"
    else
      bao_ kv put -mount="$KV_MOUNT" "$(role_prefix "$r")/canary" \
        purpose="openbao-auth.sh check: readable by the $r AppRole only" >/dev/null
      say "wrote   canary $KV_MOUNT/$(role_prefix "$r")/canary"
    fi
  done
}

# OpenBao keeps a token CIDR of one address as the bare IP, so compare without "/32".
CIDR_NORM='map(sub("/32$"; "")) | sort'
want_cidrs() { jq -cn --arg c "$APPROLE_CIDRS" '$c | split(",") | '"$CIDR_NORM"; }

# Read the roles back and fail unless they are what write_roles asked for. All public.
report_roles() {
  local r info want_cidrs
  want_cidrs="$(want_cidrs)"
  for r in $ROLES; do
    info="$(bao_ read -format=json "auth/approle/role/$r")"
    jq -e --arg p "$(role_policy "$r")" --argjson c "$want_cidrs" '.data
      | .token_policies == [$p] and .token_ttl == 3600 and .token_max_ttl == 14400
        and .secret_id_ttl == 0 and .secret_id_num_uses == 0 and .bind_secret_id == true
        and (.secret_id_bound_cidrs | '"$CIDR_NORM"') == $c and (.token_bound_cidrs | '"$CIDR_NORM"') == $c' >/dev/null <<<"$info" \
      || die "approle/$r doesn't match what apply wrote: $(jq -c '.data | {token_policies, token_ttl, token_max_ttl, secret_id_bound_cidrs, token_bound_cidrs}' <<<"$info")"
    say "        $r: policy $(role_policy "$r"), token 1h/4h, secret_id no expiry, CIDRs $APPROLE_CIDRS"
  done
}

apply() {
  find_active
  login
  ensure_kv
  write_policies
  ensure_approle
  write_roles
  write_snapshot_role
  write_canaries
  report_roles
  report_snapshot_role
  logout
  say ""
  say "next: openbao/openbao-auth.sh credentials $ROLES   (then: check)"
  say "      openbao/openbao-auth.sh snapshot-credentials   (HOMELAB-96)"
}

# --- credentials -------------------------------------------------------------------------

# Store stdin in pass unless the entry already holds exactly that. Compared by hash.
store_in_pass() {
  local entry="$1" value
  value="$(cat)"
  if pass_ ls "$entry" >/dev/null 2>&1 \
    && [[ "$(pass_ show "$entry" | shasum -a 256)" == "$(printf '%s\n' "$value" | shasum -a 256)" ]]; then
    say "ok      pass $entry unchanged"
    return 0
  fi
  printf '%s\n' "$value" | pass_ insert -m -f "$entry" >/dev/null
  [[ "$(pass_ show "$entry" | shasum -a 256)" == "$(printf '%s\n' "$value" | shasum -a 256)" ]] \
    || die "pass $entry doesn't hold what was written"
  say "stored  pass $entry"
}

issue_credentials() {
  local r="$1" json accessor old a
  # role_id first: it's stable, so a re-run leaves it alone.
  bao_ read -field=role_id "auth/approle/role/$r/role-id" | store_in_pass "$(role_id_entry "$r")"

  old="$(bao_ list -format=json "auth/approle/role/$r/secret-id" 2>/dev/null | jq -r '.[]' || true)"
  json="$(bao_ write -format=json -f "auth/approle/role/$r/secret-id")" || die "$r: issuing a secret_id failed"
  accessor="$(printf '%s' "$json" | jq -r '.data.secret_id_accessor')"
  if ! printf '%s' "$json" | jq -r '.data.secret_id' | store_in_pass "$(secret_id_entry "$r")"; then
    json=""
    bao_ write "auth/approle/role/$r/secret-id-accessor/destroy" secret_id_accessor="$accessor" >/dev/null \
      || say "warning: destroy secret_id accessor $accessor on approle/$r by hand"
    die "$r: storing the secret_id in pass failed; the new secret_id was destroyed"
  fi
  json=""
  say "issued  $r: secret_id accessor $accessor"

  # One live secret_id per role: the one in pass. Accessors aren't secret.
  for a in $old; do
    [[ "$a" == "$accessor" ]] && continue
    bao_ write "auth/approle/role/$r/secret-id-accessor/destroy" secret_id_accessor="$a" >/dev/null
    say "revoked $r: older secret_id accessor $a"
  done
}

credentials() {
  local r
  [[ $# -gt 0 ]] || die "usage: $0 credentials ROLE... (roles: $ROLES)"
  for r in "$@"; do role_policy "$r" >/dev/null; done
  find_active
  login
  for r in "$@"; do issue_credentials "$r"; done
  logout
}

# --- check -------------------------------------------------------------------------------

check_role() {
  local r="$1" p prefix other token out
  p="$(role_policy "$r")"
  prefix="$(role_prefix "$r")"
  for other in $ROLES; do [[ "$other" != "$r" ]] && break; done

  token="$(approle_token "$r")"

  out="$(jq -cn \
    --argjson t "$(VAULT_TOKEN="$token" bao token lookup -format=json)" \
    --arg own "$(VAULT_TOKEN="$token" bao token capabilities "$KV_MOUNT/data/$prefix/canary")" \
    --arg other "$(VAULT_TOKEN="$token" bao token capabilities "$KV_MOUNT/data/$(role_prefix "$other")/canary")" \
    --arg sys "$(VAULT_TOKEN="$token" bao token capabilities "sys/policies/acl/$p")" \
    '{policies: ($t.data.policies | sort), ttl: $t.data.ttl, cidrs: ($t.data.bound_cidrs // [] | '"$CIDR_NORM"'),
      own: $own, other: $other, sys: $sys}')"
  local canary=0 other_read=0
  VAULT_TOKEN="$token" bao kv get -mount="$KV_MOUNT" -field=purpose "$prefix/canary" >/dev/null 2>&1 && canary=1
  VAULT_TOKEN="$token" bao kv get -mount="$KV_MOUNT" -field=purpose "$(role_prefix "$other")/canary" >/dev/null 2>&1 && other_read=1
  VAULT_TOKEN="$token" bao token revoke -self >/dev/null 2>&1 || say "warning: $r: revoking the test token failed; it expires within the hour"
  token=""

  jq -e --arg p "$p" --argjson c "$(want_cidrs)" '
    .policies == (["default", $p] | sort) and .ttl <= 3600 and .cidrs == $c
    and .own == "read" and .other == "deny" and .sys == "deny"' >/dev/null <<<"$out" \
    || die "$r: the token is not what the role should grant: $out"
  [[ $canary -eq 1 ]] || die "$r: can't read its own canary $KV_MOUNT/$prefix/canary (run apply?)"
  [[ $other_read -eq 0 ]] || die "$r: read the $other canary; it must be denied"
  say "ok      $r: login; $(jq -r '"policies \(.policies | join(",")), ttl \(.ttl)s, cidrs \(.cidrs | join(","))"' <<<"$out")"
  say "ok      $r: reads $KV_MOUNT/$prefix/canary; denied $KV_MOUNT/$(role_prefix "$other")/* and sys/policies"
}

# The same credentials from a node's own loopback, outside APPROLE_CIDRS, must be refused.
# They cross over SSH on stdin only. A login that works anyway is revoked on the spot.
check_refused_outside_cidrs() {
  local r="$1" rc=0 out
  # shellcheck disable=SC2016,SC2086  # expanded on the node; OPENBAO_NODE_ENV is VAR=value words
  out="$(approle_creds_json "$r" | on_node bash -c '
    if body=$(env "$@" bao write -format=json auth/approle/login - 2>&1); then
      t=$(printf "%s" "$body" | jq -r ".auth.client_token")
      VAULT_TOKEN=$t env "$@" bao token revoke -self >/dev/null 2>&1
      exit 0
    fi
    case "$body" in *unauthorized*|*"source address"*) exit 1 ;; esac
    printf "%s\n" "$body" | head -n 3; exit 2
  ' bash $OPENBAO_NODE_ENV)" || rc=$?
  case $rc in
    1) say "ok      $r: login from $NODE's loopback (outside $APPROLE_CIDRS) refused" ;;
    0) die "$r: logged in from $NODE's loopback, outside $APPROLE_CIDRS (token revoked); fix the role's CIDRs" ;;
    *) die "$r: the refusal test didn't run cleanly (exit $rc): $out" ;;
  esac
}

check() {
  local r roles="${*:-$ROLES}"
  for r in $roles; do role_policy "$r" >/dev/null; done
  unset VAULT_TOKEN
  find_reachable
  for r in $roles; do
    check_role "$r"
    check_refused_outside_cidrs "$r"
  done
}

# --- snapshot-agent (HOMELAB-96) ---------------------------------------------------------
#
# The Raft snapshot timer on each vault node (ansible role snapshots) logs in with this
# role. Unlike the workstation roles, each node holds its own secret_id, bound to its own
# address, and nothing is kept in pass: a lost or leaked one is replaced by running
# snapshot-credentials again. The job logs in to the node's own address, not 127.0.0.1, so
# the source address it presents is the node's.

SNAPSHOT_ROLE="snapshot-agent"
SNAPSHOT_CREDS="/etc/openbao/snapshot-approle.json"

snapshot_cidrs() {
  local n out=""
  for n in $OPENBAO_NODES; do out="${out:+$out,}$n/32"; done
  echo "$out"
}

write_snapshot_role() {
  [[ -f "$POLICY_DIR/$SNAPSHOT_ROLE.hcl" ]] || die "$POLICY_DIR/$SNAPSHOT_ROLE.hcl not found"
  bao_ policy write "$SNAPSHOT_ROLE" - <"$POLICY_DIR/$SNAPSHOT_ROLE.hcl" >/dev/null
  say "ok      policy $SNAPSHOT_ROLE (from openbao/policies/$SNAPSHOT_ROLE.hcl)"
  # A snapshot takes seconds; a token outlives the job by minutes at most.
  bao_ write "auth/approle/role/$SNAPSHOT_ROLE" token_policies="$SNAPSHOT_ROLE" token_type=service \
    token_ttl=15m token_max_ttl=15m token_num_uses=0 \
    secret_id_ttl=0 secret_id_num_uses=0 bind_secret_id=true \
    secret_id_bound_cidrs="$(snapshot_cidrs)" token_bound_cidrs="$(snapshot_cidrs)" >/dev/null
  say "ok      role approle/$SNAPSHOT_ROLE"
}

report_snapshot_role() {
  local info want
  want="$(jq -cn --arg c "$(snapshot_cidrs)" '$c | split(",") | '"$CIDR_NORM")"
  info="$(bao_ read -format=json "auth/approle/role/$SNAPSHOT_ROLE")"
  jq -e --arg p "$SNAPSHOT_ROLE" --argjson c "$want" '.data
    | .token_policies == [$p] and .token_ttl == 900 and .token_max_ttl == 900
      and .secret_id_ttl == 0 and .secret_id_num_uses == 0 and .bind_secret_id == true
      and (.secret_id_bound_cidrs | '"$CIDR_NORM"') == $c and (.token_bound_cidrs | '"$CIDR_NORM"') == $c' >/dev/null <<<"$info" \
    || die "approle/$SNAPSHOT_ROLE doesn't match what apply wrote: $(jq -c '.data | {token_policies, token_ttl, token_max_ttl, secret_id_bound_cidrs, token_bound_cidrs}' <<<"$info")"
  say "        $SNAPSHOT_ROLE: policy $SNAPSHOT_ROLE, token 15m, secret_id no expiry, CIDRs $(snapshot_cidrs)"
}

# SSH to a vault node other than the active one ($NODE stays the active node for bao_).
on_host() {
  local host="$1"
  shift
  # shellcheck disable=SC2029  # expanding on the client side is the point
  "$OPENBAO_SSH" "${OPENBAO_SSH_USER}@${host}" "$(printf '%q ' "$@")"
}

# Accessors of the secret_ids issued to node IP (by their metadata), one per line.
snapshot_accessors_for() {
  local ip="$1" a
  for a in $(bao_ list -format=json "auth/approle/role/$SNAPSHOT_ROLE/secret-id" 2>/dev/null | jq -r '.[]' || true); do
    if bao_ write -format=json "auth/approle/role/$SNAPSHOT_ROLE/secret-id-accessor/lookup" secret_id_accessor="$a" \
      | jq -e --arg n "$ip" '.data.metadata.node == $n' >/dev/null; then
      echo "$a"
    fi
  done
  return 0
}

destroy_snapshot_accessor() {
  bao_ write "auth/approle/role/$SNAPSHOT_ROLE/secret-id-accessor/destroy" secret_id_accessor="$1" >/dev/null \
    || say "warning: destroy secret_id accessor $1 on approle/$SNAPSHOT_ROLE by hand"
}

# Runs as root on the node: stdin into a 0400 root:root file, renamed into place.
# shellcheck disable=SC2016  # expanded on the node
SNAPSHOT_WRITE='set -eu; umask 077; t=$(mktemp "$(dirname "$1")/.snapshot-approle.XXXXXX")
trap '\''rm -f "$t"'\'' EXIT; cat >"$t"; chown root:root "$t"; chmod 0400 "$t"; mv "$t" "$1"; trap - EXIT'

# Runs as root on the node: log in with the file from ADDR, print the token's capabilities
# on the snapshot path and on a policy, revoke it. Exit 3 when the login is refused.
# shellcheck disable=SC2016  # expanded on the node
SNAPSHOT_PROBE='set -u
if ! t=$(VAULT_ADDR="$1" bao write -field=token auth/approle/login - <"$2" 2>&1); then
  case "$t" in *unauthorized*|*"source address"*|*"permission denied"*) exit 3 ;; esac
  printf "%s
" "$t" | head -n 3; exit 2
fi
c=$(VAULT_ADDR="$1" VAULT_TOKEN=$t bao token capabilities sys/storage/raft/snapshot)
p=$(VAULT_ADDR="$1" VAULT_TOKEN=$t bao token capabilities sys/policies/acl/snapshot-agent)
VAULT_ADDR="$1" VAULT_TOKEN=$t bao token revoke -self >/dev/null 2>&1
echo "$c $p"'

issue_snapshot_credentials() {
  local ip="$1" json accessor old a out rc=0
  old="$(snapshot_accessors_for "$ip")"
  json="$(bao_ write -format=json "auth/approle/role/$SNAPSHOT_ROLE/secret-id" \
    cidr_list="$ip/32" token_bound_cidrs="$ip/32" metadata="{\"node\":\"$ip\"}")" \
    || die "$ip: issuing a secret_id failed"
  accessor="$(printf '%s' "$json" | jq -r '.data.secret_id_accessor')"

  # role_id and secret_id cross on stdin only.
  if ! { bao_ read -field=role_id "auth/approle/role/$SNAPSHOT_ROLE/role-id"; echo; printf '%s' "$json" | jq -r '.data.secret_id'; } \
    | jq -Rn '[inputs | select(length > 0)] | {role_id: .[0], secret_id: .[1]}' \
    | on_host "$ip" sudo sh -c "$SNAPSHOT_WRITE" sh "$SNAPSHOT_CREDS"; then
    json=""
    destroy_snapshot_accessor "$accessor"
    die "$ip: writing $SNAPSHOT_CREDS failed; the new secret_id was destroyed"
  fi
  json=""
  say "issued  $ip: secret_id accessor $accessor, written to $SNAPSHOT_CREDS (root 0400)"

  # From the node's own address: read on the snapshot path, nothing else.
  # shellcheck disable=SC2086  # OPENBAO_NODE_ENV holds VAR=value words
  out="$(on_host "$ip" sudo env $OPENBAO_NODE_ENV sh -c "$SNAPSHOT_PROBE" sh "https://$ip:8200" "$SNAPSHOT_CREDS")" \
    || die "$ip: logging in with the new credentials from https://$ip:8200 failed (exit $?): $out"
  [[ "$out" == "read deny" ]] || die "$ip: the token's capabilities are '$out', not 'read deny'"
  say "ok      $ip: login from $ip; reads sys/storage/raft/snapshot, denied sys/policies"

  # From loopback: outside the secret_id's CIDR, so refused.
  # shellcheck disable=SC2086
  out="$(on_host "$ip" sudo env $OPENBAO_NODE_ENV sh -c "$SNAPSHOT_PROBE" sh "https://127.0.0.1:8200" "$SNAPSHOT_CREDS")" || rc=$?
  [[ $rc -eq 3 ]] || die "$ip: a login from 127.0.0.1 wasn't refused (exit $rc, $out); fix the secret_id's CIDR"
  say "ok      $ip: login from 127.0.0.1 refused"

  for a in $old; do
    [[ "$a" == "$accessor" ]] && continue
    destroy_snapshot_accessor "$a"
    say "revoked $ip: older secret_id accessor $a"
  done
}

snapshot_credentials() {
  local ip nodes="${*:-$OPENBAO_NODES}"
  for ip in $nodes; do
    [[ " $OPENBAO_NODES " == *" $ip "* ]] || die "$ip is not one of $OPENBAO_NODES"
  done
  find_active
  login
  for ip in $nodes; do issue_snapshot_credentials "$ip"; done
  logout
}

case "${1:-}" in
  apply) apply ;;
  credentials) shift; credentials "$@" ;;
  check) shift; check "$@" ;;
  snapshot-credentials) shift; snapshot_credentials "$@" ;;
  *) die "usage: $0 apply|credentials ROLE...|check [ROLE...]|snapshot-credentials [NODE...]" ;;
esac
