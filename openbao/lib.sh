# shellcheck shell=bash
# Shared by openbao/openbao-auth.sh, openbao/k8s-auth.sh and tofu/proxmox-token.sh. Source it; don't run it.
#
# Root operations run over SSH against the active node's own localhost. The root token goes
# from pass into the node's token helper without being shown, and logout removes it.
# Workstation operations log in with an AppRole whose credentials come from pass on stdin.
# Secrets never become arguments or here-strings (bash 3.2 writes those to a temporary file).

OPENBAO_NODES="${OPENBAO_NODES:-192.168.40.20 192.168.40.21 192.168.40.22}"
OPENBAO_SSH_USER="${OPENBAO_SSH_USER:-dalton}"
OPENBAO_SSH="${OPENBAO_SSH:-ssh}"     # overridable for tests
# Off the LAN, reach the nodes through a VLAN 40 host that Tailscale routes to, for example
# OPENBAO_SSH_JUMP=root@192.168.40.58 (pve-03). The nodes accept SSH from VLAN 40.
OPENBAO_SSH_JUMP="${OPENBAO_SSH_JUMP:-}"
OPENBAO_PASS="${OPENBAO_PASS:-pass}"  # overridable for tests
OPENBAO_ROOT_TOKEN_ENTRY="${OPENBAO_ROOT_TOKEN_ENTRY:-homelab/vault/recovery-keys}"
# How a node reaches its own API (HOMELAB-55 put every listener on TLS), and how the
# workstation reaches a node: by IP, which the listener certificates carry as a SAN.
OPENBAO_NODE_ENV="${OPENBAO_NODE_ENV:-VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/etc/openbao/ca.pem}"
OPENBAO_ADDR_TEMPLATE="${OPENBAO_ADDR_TEMPLATE:-https://%s:8200}"
export VAULT_CACERT="${VAULT_CACERT:-$ROOT_DIR/pki/homelab-root-ca.crt}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }

NODE=""
LOGGED_IN=0

ssh_() {
  if [[ -n "$OPENBAO_SSH_JUMP" ]]; then
    "$OPENBAO_SSH" -J "$OPENBAO_SSH_JUMP" "$@"
  else
    "$OPENBAO_SSH" "$@"
  fi
}

on_node() {
  # shellcheck disable=SC2029  # expanding on the client side is the point
  ssh_ "${OPENBAO_SSH_USER}@${NODE}" "$(printf '%q ' "$@")"
}
# SSH to a vault node other than the active one ($NODE stays the active node for bao_).
on_host() {
  local host="$1"
  shift
  # shellcheck disable=SC2029  # expanding on the client side is the point
  ssh_ "${OPENBAO_SSH_USER}@${host}" "$(printf '%q ' "$@")"
}
# shellcheck disable=SC2086  # OPENBAO_NODE_ENV holds VAR=value words
bao_() { on_node env $OPENBAO_NODE_ENV bao "$@"; }
pass_() { "$OPENBAO_PASS" "$@"; }

logout() {
  if [[ $LOGGED_IN -eq 1 ]]; then
    on_node rm -f .vault-token || say "warning: remove ~/.vault-token on $NODE by hand"
    LOGGED_IN=0
  fi
}

find_active() {
  local n leader
  for n in $OPENBAO_NODES; do
    NODE="$n"
    leader="$(bao_ read -format=json sys/leader 2>/dev/null)" || continue
    if jq -e '.data.ha_enabled == false or .data.is_self == true' >/dev/null <<<"$leader"; then
      say "active node: $NODE"
      return 0
    fi
  done
  die "no active node among $OPENBAO_NODES"
}

login() {
  pass_ ls "$OPENBAO_ROOT_TOKEN_ENTRY" >/dev/null 2>&1 || die "pass entry $OPENBAO_ROOT_TOKEN_ENTRY not found"
  LOGGED_IN=1
  pass_ show "$OPENBAO_ROOT_TOKEN_ENTRY" | jq -r '.root_token // empty' | bao_ login -no-print - >/dev/null \
    || die "bao login failed on $NODE"
}

# Point VAULT_ADDR at the first node that answers over TLS. Any node will do: a standby
# forwards to the active node.
find_reachable() {
  local n addr
  unset VAULT_ADDR
  for n in $OPENBAO_NODES; do
    # shellcheck disable=SC2059  # the template is ours
    addr="$(printf "$OPENBAO_ADDR_TEMPLATE" "$n")"
    if curl -s -o /dev/null --cacert "$VAULT_CACERT" "$addr/v1/sys/health"; then
      NODE="$n"
      export VAULT_ADDR="$addr"
      say "openbao: $VAULT_ADDR"
      return 0
    fi
  done
  die "no node answers over TLS from here (VAULT_CACERT=$VAULT_CACERT); run on the LAN"
}

# The AppRole login body for ROLE, built from pass on stdout.
approle_creds_json() {
  local r="$1"
  if ! pass_ ls "homelab/vault/$r-role-id" >/dev/null 2>&1 || ! pass_ ls "homelab/vault/$r-secret-id" >/dev/null 2>&1; then
    die "$r: pass has no AppRole credentials; run openbao/openbao-auth.sh credentials $r"
  fi
  { pass_ show "homelab/vault/$r-role-id" | head -n 1; pass_ show "homelab/vault/$r-secret-id" | head -n 1; } \
    | jq -Rn '[inputs] | {role_id: .[0], secret_id: .[1]}'
}

# Log in from the workstation as ROLE; prints the token. Call find_reachable first.
approle_token() {
  local r="$1" token
  token="$(approle_creds_json "$r" | bao write -format=json auth/approle/login - | jq -r '.auth.client_token // empty')" \
    || die "$r: AppRole login failed from this address (logins work from VLAN 10 only)"
  [[ -n "$token" ]] || die "$r: AppRole login returned no token"
  printf '%s\n' "$token"
}
