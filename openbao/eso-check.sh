#!/usr/bin/env bash
# HOMELAB-109 (Phase 2.3): end-to-end test of External Secrets Operator on homelab-prod.
#
#   openbao/eso-check.sh
#
# 1. ESO's HelmRelease is Ready, ClusterSecretStore/openbao is Ready, and its CA ConfigMap
#    (homelab-gitops infrastructure/configs/external-secrets) is pki/homelab-root-ca.crt.
# 2. Writes a random value to secret/k8s/homelab-prod/smoke. An ExternalSecret in a scratch
#    namespace must sync it into a Secret with exactly that key and value.
# 3. Writes a new random value. The Secret must follow within the refresh interval (plus
#    SLACK seconds for the reconcile queue).
# 4. An ExternalSecret for secret/terraform/canary, outside the eso policy, must fail with
#    OpenBao's "permission denied" and create no Secret.
# 5. Deletes the namespace and secret/k8s/homelab-prod/smoke.
#
# Values are compared as SHA-256 hashes and never printed. The smoke values are random and
# guard nothing, but they're handled like real secrets: written to the node over SSH stdin
# from a mode-600 temporary file, never on a command line.
#
# Needs the root token and kubectl. Run it from a plain terminal on the LAN, like
# k8s-auth.sh apply.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"

CLUSTER="homelab-prod"
K8S_KUBECONFIG="${K8S_KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
KV_MOUNT="secret"
SMOKE="k8s/$CLUSTER/smoke"
OUTSIDE="terraform/canary"
STORE="openbao"
ESO_NS="external-secrets"
CHECK_NS="eso-check"
CHECK_LABEL="homelab.internal/created-by=eso-check"
REFRESH="${REFRESH:-15}"
SLACK="${SLACK:-15}"

kc() { (cd "$ROOT_DIR" && KUBECONFIG="$K8S_KUBECONFIG" mise exec -- kubectl --context "$CLUSTER" "$@"); }

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  kc delete namespace "$CHECK_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [[ $LOGGED_IN -eq 1 ]]; then
    bao_ kv metadata delete -mount="$KV_MOUNT" "$SMOKE" >/dev/null 2>&1 \
      || say "warning: delete $KV_MOUNT/$SMOKE by hand"
  fi
  logout
}
trap cleanup EXIT

sha() { shasum -a 256 | awk '{print $1}'; }

# --- 1. ESO and the store ----------------------------------------------------------------

check_eso() {
  local ready reason cm_hash ca_hash
  kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (K8S_KUBECONFIG=$K8S_KUBECONFIG)"
  ready="$(kc -n "$ESO_NS" get helmrelease external-secrets \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.spec.chart.spec.version}' 2>/dev/null)" \
    || die "no HelmRelease $ESO_NS/external-secrets; has Flux applied homelab-gitops infrastructure/controllers/external-secrets?"
  [[ "${ready%% *}" == True ]] || die "HelmRelease $ESO_NS/external-secrets isn't Ready: $ready"
  say "ok      HelmRelease $ESO_NS/external-secrets Ready (chart ${ready#* })"

  cm_hash="$(kc -n "$ESO_NS" get configmap homelab-root-ca -o json | jq -r '.data["ca.crt"]' \
    | openssl x509 -outform der | sha)" || die "ConfigMap $ESO_NS/homelab-root-ca missing or not a certificate"
  ca_hash="$(openssl x509 -in "$ROOT_DIR/pki/homelab-root-ca.crt" -outform der | sha)"
  [[ "$cm_hash" == "$ca_hash" ]] \
    || die "ConfigMap $ESO_NS/homelab-root-ca isn't pki/homelab-root-ca.crt (sha256 $cm_hash, want $ca_hash)"
  say "ok      ConfigMap $ESO_NS/homelab-root-ca is pki/homelab-root-ca.crt"

  reason="$(kc get clustersecretstore "$STORE" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}')" \
    || die "no ClusterSecretStore $STORE; has Flux applied homelab-gitops infrastructure/configs/external-secrets?"
  [[ "${reason%% *}" == True ]] || die "ClusterSecretStore $STORE isn't Ready: $reason"
  say "ok      ClusterSecretStore $STORE Ready (${reason#* })"
}

# --- 2-4. KV and ExternalSecrets ---------------------------------------------------------

# Write a fresh random value to the smoke path and print its hash.
write_smoke() {
  local f="$TMP/value"
  openssl rand -hex 32 | tr -d '\n' >"$f"
  bao_ kv put -mount="$KV_MOUNT" "$SMOKE" value=- <"$f" >/dev/null || die "writing $KV_MOUNT/$SMOKE failed"
  sha <"$f"
  rm -f "$f"
}

# The Secret's key names, and the hash of its "value" key. Never the value itself.
secret_keys() { kc -n "$CHECK_NS" get secret "$1" -o json 2>/dev/null | jq -r '.data // {} | keys | join(",")'; }
secret_hash() { kc -n "$CHECK_NS" get secret "$1" -o json 2>/dev/null | jq -r '.data.value // empty' | base64 -d | sha; }

external_secret() {
  local name="$1" key="$2"
  jq -n --arg name "$name" --arg ns "$CHECK_NS" --arg store "$STORE" --arg key "$key" \
    --arg refresh "${REFRESH}s" '{
    apiVersion: "external-secrets.io/v1", kind: "ExternalSecret",
    metadata: {name: $name, namespace: $ns},
    spec: {
      refreshInterval: $refresh,
      secretStoreRef: {kind: "ClusterSecretStore", name: $store},
      target: {name: $name},
      data: [{secretKey: "value", remoteRef: {key: $key, property: "value"}}]
    }}'
}

es_condition() {
  kc -n "$CHECK_NS" get externalsecret "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}|{.status.conditions[?(@.type=="Ready")].reason}|{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || true
}

# Wait until the ExternalSecret's Ready condition has STATUS; print "status|reason|message".
wait_es() {
  local name="$1" want="$2" timeout="$3" c i
  for ((i = 0; i < timeout; i += 2)); do
    c="$(es_condition "$name")"
    [[ "${c%%|*}" == "$want" ]] && { printf '%s\n' "$c"; return 0; }
    sleep 2
  done
  printf '%s\n' "$c"
  return 1
}

check_sync() {
  local h1 h2 c ev keys start elapsed got
  kc delete namespace "$CHECK_NS" --ignore-not-found --wait=true >/dev/null
  kc create namespace "$CHECK_NS" >/dev/null
  kc label namespace "$CHECK_NS" "$CHECK_LABEL" >/dev/null

  h1="$(write_smoke)"
  say "wrote   $KV_MOUNT/$SMOKE (random value, not shown)"
  external_secret smoke "$SMOKE" | kc apply -f - >/dev/null
  external_secret outside "$OUTSIDE" | kc apply -f - >/dev/null

  c="$(wait_es smoke True 60)" || die "ExternalSecret smoke didn't sync in 60s: $c"
  keys="$(secret_keys smoke)"
  [[ "$keys" == value ]] || die "Secret $CHECK_NS/smoke has keys [$keys], want [value]"
  [[ "$(secret_hash smoke)" == "$h1" ]] || die "Secret $CHECK_NS/smoke doesn't hold the value just written"
  [[ "$(kc -n "$CHECK_NS" get secret smoke -o jsonpath='{.metadata.ownerReferences[0].kind}')" == ExternalSecret ]] \
    || die "Secret $CHECK_NS/smoke isn't owned by its ExternalSecret"
  say "ok      ExternalSecret smoke synced: Secret $CHECK_NS/smoke has key [value], sha256 matches the KV value"

  h2="$(write_smoke)"
  start="$(date +%s)"
  say "wrote   $KV_MOUNT/$SMOKE again; waiting up to $((REFRESH + SLACK))s (refresh ${REFRESH}s + ${SLACK}s)"
  while :; do
    got="$(secret_hash smoke)"
    elapsed=$(($(date +%s) - start))
    [[ "$got" == "$h2" ]] && break
    ((elapsed <= REFRESH + SLACK)) || die "Secret $CHECK_NS/smoke still holds the old value after ${elapsed}s"
    sleep 1
  done
  say "ok      Secret $CHECK_NS/smoke took the new value after ${elapsed}s"

  # The Ready condition carries a generic message; ESO puts the provider's error in an Event.
  c="$(wait_es outside False 60)" || die "ExternalSecret outside isn't failing after 60s: $c"
  ev="$(kc -n "$CHECK_NS" get events --field-selector involvedObject.kind=ExternalSecret,involvedObject.name=outside,type=Warning \
    -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' | grep -m 1 -i 'permission denied' || true)"
  [[ "$c" == *"permission denied"* || -n "$ev" ]] \
    || die "ExternalSecret outside failed, but not with permission denied: $c"
  if kc -n "$CHECK_NS" get secret outside >/dev/null 2>&1; then die "Secret $CHECK_NS/outside exists; it shouldn't"; fi
  say "ok      ExternalSecret outside ($KV_MOUNT/$OUTSIDE) refused: $(cut -d'|' -f2-3 <<<"$c" | tr '|' ' ')"
  [[ -z "$ev" ]] || say "        event: $(head -c 300 <<<"$ev")"
}

check_eso
find_active
login
check_sync
say "ok      ESO on $CLUSTER: syncs $KV_MOUNT/k8s/$CLUSTER/*, follows updates, refuses paths outside the policy"
