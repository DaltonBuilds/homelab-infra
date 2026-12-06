#!/usr/bin/env bash
# HOMELAB-107 (Phase 2.2): OpenBao Kubernetes auth for homelab-prod. In-cluster consumers log
# in to auth/k8s-homelab-prod with a ServiceAccount token. No OpenBao token lives in the cluster.
#
#   openbao/k8s-auth.sh apply   copy the TokenReview account's token (homelab-gitops
#                               infrastructure/configs/openbao-tokenreview) and the cluster CA
#                               into the backend; write the eso and cert-manager policies and
#                               roles and the KV canary; then read them back
#   openbao/k8s-auth.sh check   from test pods: the right ServiceAccount, namespace and audience
#                               log in and get exactly their policy; every other combination is
#                               refused. Deletes everything it created.
#
# apply needs the root token and kubectl. Run it from a plain terminal on the LAN (SSH to the
# vault nodes), the same way as openbao-auth.sh apply. The reviewer token goes from kubectl to
# the node on stdin only. check needs only kubectl, so it also works over Tailscale: the
# pods, not the workstation, talk to OpenBao.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=openbao/lib.sh
. "$ROOT_DIR/openbao/lib.sh"
POLICY_DIR="$ROOT_DIR/openbao/policies"

CLUSTER="homelab-prod"
AUTH_PATH="k8s-$CLUSTER"
# ansible/playbooks/kubeconfig.yaml writes it; its credentials come from pass.
K8S_KUBECONFIG="${K8S_KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
# The single control-plane node. Its serving certificate carries this IP.
K8S_HOST="${K8S_HOST:-https://192.168.50.30:6443}"
# Pods reach OpenBao masqueraded to their node's address, so tokens work from VLAN 50 only.
K8S_CIDRS="${K8S_CIDRS:-192.168.50.0/24}"
REVIEWER_NS="kube-system"
REVIEWER="openbao-tokenreview"
KV_MOUNT="secret"
CANARY="k8s/$CLUSTER/canary"
ROLES="eso cert-manager"

# Each role's policy, ServiceAccount (namespace/name) and token audience. ESO's
# ClusterSecretStore sets serviceAccountRef.audiences [openbao] (2.3). cert-manager uses
# vault://<issuer> for a ClusterIssuer; 2.4's is openbao-internal.
role_policy() {
  case "$1" in
    eso) echo "eso-$CLUSTER" ;;
    cert-manager) echo "cert-manager-$CLUSTER" ;;
    *) die "unknown role $1 (expected: $ROLES)" ;;
  esac
}
role_sa() {
  case "$1" in
    eso) echo "external-secrets/external-secrets" ;;
    cert-manager) echo "cert-manager/cert-manager" ;;
  esac
}
role_audience() {
  case "$1" in
    eso) echo "openbao" ;;
    cert-manager) echo "vault://openbao-internal" ;;
  esac
}

kc() { (cd "$ROOT_DIR" && KUBECONFIG="$K8S_KUBECONFIG" mise exec -- kubectl --context "$CLUSTER" "$@"); }

# --- apply -------------------------------------------------------------------------------

REVIEWER_CA=""

read_cluster() {
  local secret code
  [[ "$(kc auth can-i create tokenreviews.authentication.k8s.io \
    --as="system:serviceaccount:$REVIEWER_NS:$REVIEWER")" == "yes" ]] \
    || die "$REVIEWER_NS/$REVIEWER can't create TokenReviews; has Flux applied homelab-gitops infrastructure/configs/openbao-tokenreview?"
  secret="$(kc -n "$REVIEWER_NS" get secret "$REVIEWER" -o json)" \
    || die "no Secret $REVIEWER_NS/$REVIEWER; has Flux applied homelab-gitops infrastructure/configs/openbao-tokenreview?"
  jq -e '.type == "kubernetes.io/service-account-token" and (.data.token | length > 0) and (.data["ca.crt"] | length > 0)' \
    >/dev/null <<<"$secret" || die "Secret $REVIEWER_NS/$REVIEWER has no token yet"
  REVIEWER_CA="$(jq -r '.data["ca.crt"] | @base64d' <<<"$secret")"
  secret=""
  say "ok      $REVIEWER_NS/$REVIEWER: may create TokenReviews; token Secret filled"

  # The CA must validate the URL OpenBao will call. Any HTTP status will do; TLS is the test.
  code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' --cacert <(printf '%s\n' "$REVIEWER_CA") "$K8S_HOST/version")" \
    || die "$K8S_HOST doesn't validate against the cluster CA from here (curl exit $?)"
  say "ok      $K8S_HOST validates against the cluster CA (HTTP $code)"
}

# Every vault node may become active, so each must reach the API and trust its certificate.
# shellcheck disable=SC2016  # expanded on the node
NODE_API_PROBE='f=$(mktemp); cat >"$f"; curl -s -o /dev/null -m 10 -w "%{http_code}" --cacert "$f" "$1/version"; rc=$?; rm -f "$f"; exit $rc'

check_nodes_reach_api() {
  local n code
  for n in $OPENBAO_NODES; do
    code="$(printf '%s\n' "$REVIEWER_CA" | on_host "$n" sh -c "$NODE_API_PROBE" sh "$K8S_HOST")" \
      || die "$n can't reach $K8S_HOST with a valid certificate (curl exit $?); check the VLAN 40 -> 50 firewall rule for 6443"
    say "ok      $n reaches $K8S_HOST (HTTP $code)"
  done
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

ensure_auth() {
  local auths
  auths="$(bao_ auth list -format=json)"
  if jq -e --arg m "$AUTH_PATH/" 'has($m)' >/dev/null <<<"$auths"; then
    jq -e --arg m "$AUTH_PATH/" '.[$m].type == "kubernetes"' >/dev/null <<<"$auths" \
      || die "auth/$AUTH_PATH/ is mounted but isn't kubernetes; inspect it by hand"
    say "ok      auth $AUTH_PATH/"
  else
    say "enabling auth $AUTH_PATH/"
    bao_ auth enable -path="$AUTH_PATH" -description="$CLUSTER ServiceAccounts (HOMELAB-107)" kubernetes >/dev/null
  fi
}

# The whole config goes as JSON on stdin, so the reviewer token is never an argument.
# disable_local_ca_jwt: OpenBao doesn't run in a cluster, so it never looks for a local token.
# The issuer isn't set: OpenBao leaves iss validation off, and the TokenReview already proves
# the JWT is this cluster's.
write_config() {
  kc -n "$REVIEWER_NS" get secret "$REVIEWER" -o json \
    | jq --arg host "$K8S_HOST" '{kubernetes_host: $host, kubernetes_ca_cert: (.data["ca.crt"] | @base64d),
        token_reviewer_jwt: (.data.token | @base64d), disable_local_ca_jwt: true}' \
    | bao_ write "auth/$AUTH_PATH/config" - >/dev/null \
    || die "writing auth/$AUTH_PATH/config failed"
  say "ok      auth/$AUTH_PATH/config: $K8S_HOST, cluster CA, reviewer $REVIEWER_NS/$REVIEWER"
}

write_roles() {
  local r sa
  for r in $ROLES; do
    sa="$(role_sa "$r")"
    bao_ write "auth/$AUTH_PATH/role/$r" \
      bound_service_account_names="${sa#*/}" bound_service_account_namespaces="${sa%%/*}" \
      audience="$(role_audience "$r")" token_policies="$(role_policy "$r")" token_type=service \
      token_ttl=1h token_max_ttl=1h token_bound_cidrs="$K8S_CIDRS" >/dev/null
    say "ok      role $AUTH_PATH/$r"
  done
}

write_canary() {
  if bao_ kv get -mount="$KV_MOUNT" "$CANARY" >/dev/null 2>&1; then
    say "ok      canary $KV_MOUNT/$CANARY"
  else
    bao_ kv put -mount="$KV_MOUNT" "$CANARY" \
      purpose="k8s-auth.sh check: readable by the $CLUSTER eso role" >/dev/null
    say "wrote   canary $KV_MOUNT/$CANARY"
  fi
}

# OpenBao keeps a CIDR of one address as the bare IP, so compare without "/32".
CIDR_NORM='map(sub("/32$"; "")) | sort'

report() {
  local info r sa
  info="$(bao_ read -format=json "auth/$AUTH_PATH/config")"
  jq -e --arg h "$K8S_HOST" '.data | .kubernetes_host == $h and .token_reviewer_jwt_set == true
    and .disable_local_ca_jwt == true and (.kubernetes_ca_cert | length > 0)' >/dev/null <<<"$info" \
    || die "auth/$AUTH_PATH/config isn't what apply wrote: $(jq -c '.data | del(.kubernetes_ca_cert, .pem_keys)' <<<"$info")"
  for r in $ROLES; do
    sa="$(role_sa "$r")"
    info="$(bao_ read -format=json "auth/$AUTH_PATH/role/$r")"
    jq -e --arg n "${sa#*/}" --arg ns "${sa%%/*}" --arg a "$(role_audience "$r")" --arg p "$(role_policy "$r")" \
      --argjson c "$(jq -cn --arg c "$K8S_CIDRS" '$c | split(",") | '"$CIDR_NORM")" '.data
      | .bound_service_account_names == [$n] and .bound_service_account_namespaces == [$ns]
        and .audience == $a and .token_policies == [$p] and .token_ttl == 3600 and .token_max_ttl == 3600
        and (.token_bound_cidrs | '"$CIDR_NORM"') == $c' >/dev/null <<<"$info" \
      || die "role $AUTH_PATH/$r isn't what apply wrote: $(jq -c '.data | {bound_service_account_names, bound_service_account_namespaces, audience, token_policies, token_ttl, token_max_ttl, token_bound_cidrs}' <<<"$info")"
    say "        $r: $sa, audience $(role_audience "$r"), policy $(role_policy "$r"), token 1h, CIDRs $K8S_CIDRS"
  done
}

apply() {
  trap logout EXIT
  read_cluster
  check_nodes_reach_api
  find_active
  login
  write_policies
  ensure_auth
  write_config
  write_roles
  write_canary
  report
  logout
  say ""
  say "next: openbao/k8s-auth.sh check"
}

# --- check -------------------------------------------------------------------------------

CHECK_NS="k8s-auth-check"
CHECK_LABEL="homelab.internal/created-by=k8s-auth-check"
# The same OpenBao release as the cluster, pinned by digest. Restricted pods run it as non-root.
CHECK_IMAGE="${CHECK_IMAGE:-quay.io/openbao/openbao:2.6.5@sha256:09f1eaaee351c329d75a5a89654d6e1ad4792998650c3cbf0c3513a76d9d9b6e}"
IN_CLUSTER_ADDR="${IN_CLUSTER_ADDR:-https://vault.homelab.internal:8200}"
# What each successful login's token may do, in this order.
PROBE_PATHS="$KV_MOUNT/data/$CANARY $KV_MOUNT/data/terraform/canary pki_int/sign/homelab-prod-ingress pki_int/issue/homelab-prod-ingress pki_int/sign/internal-services sys/policies/acl/eso-$CLUSTER"
expected_caps() {
  case "$1" in
    eso) echo "read|deny|deny|deny|deny|deny" ;;
    cert-manager) echo "deny|deny|create, update|deny|deny|deny" ;;
  esac
}
expected_canary() { [[ "$1" == eso ]] && echo ok || echo denied; }

# Pods: name, namespace/ServiceAccount, then the attempts as role:token=expected. Tokens:
# openbao and certmgr are projected with those roles' audiences, default is the
# automounted token (the API server's audience).
CHECK_PODS="
eso-sa      external-secrets/external-secrets eso:openbao=ok eso:default=denied cert-manager:certmgr=denied
eso-wrongsa external-secrets/default          eso:openbao=denied
eso-wrongns $CHECK_NS/external-secrets        eso:openbao=denied
cm-sa       cert-manager/cert-manager         cert-manager:certmgr=ok cert-manager:openbao=denied eso:openbao=denied
cm-wrongns  $CHECK_NS/cert-manager            cert-manager:certmgr=denied
"

# Runs in the pod. Prints only non-secret results: login outcome and refusal reason, the
# token's policies, TTL and capabilities, and whether it reads the canary.
# shellcheck disable=SC2016  # expanded in the pod
PROBE='set -u
export HOME=/tmp
tokfile() { case "$1" in default) echo /var/run/secrets/kubernetes.io/serviceaccount/token ;; *) echo "/var/run/k8s-auth-check/$1/token" ;; esac; }
for a in "$@"; do
  role=${a%%:*}; tok=${a#*:}
  if t=$(bao write -field=token "auth/$AUTH_PATH/login" role="$role" jwt=@"$(tokfile "$tok")" 2>/tmp/err); then
    export VAULT_TOKEN="$t"; t=""
    echo "LOGIN $role:$tok ok"
    echo "POLICIES $role:$tok $(bao read -field=policies auth/token/lookup-self 2>&1 | head -n 1)"
    echo "TTL $role:$tok $(bao read -field=ttl auth/token/lookup-self 2>&1 | head -n 1)"
    caps=""
    for p in $PROBE_PATHS; do caps="$caps|$(bao token capabilities "$p" 2>&1 | head -n 1)"; done
    echo "CAPS $role:$tok ${caps#|}"
    if bao kv get -mount="$KV_MOUNT" -field=purpose "$CANARY" >/dev/null 2>&1; then c=ok; else c=denied; fi
    echo "CANARY $role:$tok $c"
    bao token revoke -self >/dev/null 2>&1 || echo "WARN $role:$tok revoke failed; the token expires within the hour"
    unset VAULT_TOKEN
  else
    code=$(sed -n "s/.*Code: \([0-9]*\).*/\1/p" /tmp/err | head -n 1)
    why=$(grep "^\* " /tmp/err | head -n 1)
    case "$code" in
      4??) echo "LOGIN $role:$tok denied $code $why" ;;
      *) echo "LOGIN $role:$tok error $(head -c 300 /tmp/err | tr "\n" " ")" ;;
    esac
  fi
done'

CREATED_NS=""
CREATED_SA=""

cleanup_check() {
  local n x
  for n in $(printf '%s\n' "$CHECK_PODS" | awk 'NF {print $1}'); do
    kc delete pod -A -l "homelab.internal/k8s-auth-check=$n" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  for x in $CREATED_SA; do kc -n "${x%%/*}" delete serviceaccount "${x#*/}" --ignore-not-found >/dev/null 2>&1 || true; done
  for x in external-secrets cert-manager "$CHECK_NS"; do
    kc -n "$x" delete configmap k8s-auth-check-ca --ignore-not-found >/dev/null 2>&1 || true
  done
  for x in $CREATED_NS; do kc delete namespace "$x" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  [[ -z "$CREATED_NS$CREATED_SA" ]] || say "cleaned up: namespaces [${CREATED_NS# }], ServiceAccounts [${CREATED_SA# }]"
}

# Namespaces and ServiceAccounts that don't exist yet are created for the test, labelled,
# and deleted afterwards. Ones that exist (ESO and cert-manager from 2.3/2.4) are left alone.
ensure_ns() {
  kc get namespace "$1" >/dev/null 2>&1 && return 0
  kc create namespace "$1" >/dev/null
  kc label namespace "$1" "$CHECK_LABEL" >/dev/null
  CREATED_NS="$CREATED_NS $1"
}
ensure_sa() {
  local ns="${1%%/*}" sa="${1#*/}"
  if [[ "$sa" == default ]]; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do kc -n "$ns" get serviceaccount default >/dev/null 2>&1 && return 0; sleep 1; done
    die "$ns has no default ServiceAccount"
  fi
  kc -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1 && return 0
  kc -n "$ns" create serviceaccount "$sa" >/dev/null
  kc -n "$ns" label serviceaccount "$sa" "$CHECK_LABEL" >/dev/null
  CREATED_SA="$CREATED_SA $1"
}

# A restricted-profile pod that runs PROBE once with the given attempts.
pod_json() {
  local name="$1" ns="$2" sa="$3"
  shift 3
  jq -n --arg name "k8s-auth-check-$name" --arg label "$name" --arg ns "$ns" --arg sa "$sa" \
    --arg image "$CHECK_IMAGE" --arg probe "$PROBE" --arg addr "$IN_CLUSTER_ADDR" \
    --arg auth "$AUTH_PATH" --arg paths "$PROBE_PATHS" --arg kv "$KV_MOUNT" --arg canary "$CANARY" \
    --arg aud_openbao "$(role_audience eso)" --arg aud_certmgr "$(role_audience cert-manager)" \
    '$ARGS.positional as $attempts | {
      apiVersion: "v1", kind: "Pod",
      metadata: {name: $name, namespace: $ns, labels: {"homelab.internal/k8s-auth-check": $label}},
      spec: {
        serviceAccountName: $sa, restartPolicy: "Never", activeDeadlineSeconds: 180,
        securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: "RuntimeDefault"}},
        containers: [{
          name: "probe", image: $image,
          command: (["/bin/sh", "-c", $probe, "probe"] + $attempts),
          env: [{name: "VAULT_ADDR", value: $addr}, {name: "VAULT_CACERT", value: "/etc/k8s-auth-check/ca.crt"},
                {name: "AUTH_PATH", value: $auth}, {name: "PROBE_PATHS", value: $paths},
                {name: "KV_MOUNT", value: $kv}, {name: "CANARY", value: $canary}],
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
          resources: {requests: {cpu: "10m", memory: "32Mi"}, limits: {memory: "128Mi"}},
          volumeMounts: [{name: "ca", mountPath: "/etc/k8s-auth-check", readOnly: true},
                         {name: "openbao", mountPath: "/var/run/k8s-auth-check/openbao", readOnly: true},
                         {name: "certmgr", mountPath: "/var/run/k8s-auth-check/certmgr", readOnly: true}]
        }],
        volumes: [
          {name: "ca", configMap: {name: "k8s-auth-check-ca"}},
          {name: "openbao", projected: {sources: [{serviceAccountToken: {audience: $aud_openbao, expirationSeconds: 600, path: "token"}}]}},
          {name: "certmgr", projected: {sources: [{serviceAccountToken: {audience: $aud_certmgr, expirationSeconds: 600, path: "token"}}]}}
        ]
      }
    }' --args "$@"
}

# A bracketed or plain word list, sorted, for comparing policy lists.
words() { tr -d '[]' <<<"$1" | tr ' ' '\n' | sed '/^$/d' | sort | paste -sd' ' -; }

# Compare one pod's output with what its attempts expect. Returns non-zero on any mismatch.
judge() {
  local name="$1" sa="$2" logs="$3" fail=0 a role tok want line got
  shift 3
  for a in "$@"; do
    role="${a%%:*}"; tok="${a#*:}"; want="${tok#*=}"; tok="${tok%%=*}"
    line="$(grep "^LOGIN $role:$tok " <<<"$logs" || true)"
    got="$(awk '{print $3}' <<<"$line")"
    if [[ "$got" != "$want" ]]; then
      say "FAIL    $sa as $role ($tok token): expected $want, got: ${line:-no output}"
      fail=1
      continue
    fi
    if [[ "$want" == denied ]]; then
      say "ok      $sa as $role ($tok token): refused, $(cut -d' ' -f4- <<<"$line")"
      continue
    fi
    local pol ttl caps canary
    pol="$(sed -n "s/^POLICIES $role:$tok //p" <<<"$logs")"
    ttl="$(sed -n "s/^TTL $role:$tok //p" <<<"$logs")"
    caps="$(sed -n "s/^CAPS $role:$tok //p" <<<"$logs")"
    canary="$(sed -n "s/^CANARY $role:$tok //p" <<<"$logs")"
    if [[ "$(words "$pol")" != "$(words "default $(role_policy "$role")")" || ! "$ttl" =~ ^[0-9]+$ || "$ttl" -gt 3600 \
      || "$caps" != "$(expected_caps "$role")" || "$canary" != "$(expected_canary "$role")" ]]; then
      say "FAIL    $sa as $role: token policies $pol, ttl $ttl, capabilities $caps, canary $canary"
      say "        expected [default $(role_policy "$role")], ttl <= 3600, capabilities $(expected_caps "$role"), canary $(expected_canary "$role")"
      say "        (capabilities in order: $PROBE_PATHS)"
      fail=1
      continue
    fi
    say "ok      $sa as $role: login; policies $pol, ttl ${ttl}s; canary $canary; capabilities as expected"
  done
  grep '^WARN ' <<<"$logs" | sed "s/^WARN /warning: $name /" >&2 || true
  return $fail
}

check() {
  local name nsa rest ns phase logs fail=0
  trap cleanup_check EXIT
  kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (K8S_KUBECONFIG=$K8S_KUBECONFIG)"

  for ns in external-secrets cert-manager "$CHECK_NS"; do
    ensure_ns "$ns"
    kc -n "$ns" create configmap k8s-auth-check-ca --from-file=ca.crt="$VAULT_CACERT" \
      --dry-run=client -o yaml | kc apply -f - >/dev/null
  done
  # fd 3, so that kubectl can't read the list.
  while read -r name nsa rest <&3; do
    [[ -n "$name" ]] || continue
    ensure_sa "$nsa"
    # shellcheck disable=SC2086,SC2046  # rest is the attempt list, split on purpose
    pod_json "$name" "${nsa%%/*}" "${nsa#*/}" $(printf '%s\n' $rest | sed 's/=.*//') | kc apply -f - >/dev/null
  done 3<<<"$CHECK_PODS"
  say "started test pods; waiting for them to finish"

  while read -r name nsa rest <&3; do
    [[ -n "$name" ]] || continue
    ns="${nsa%%/*}"
    kc -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s "pod/k8s-auth-check-$name" >/dev/null 2>&1 || true
    phase="$(kc -n "$ns" get pod "k8s-auth-check-$name" -o jsonpath='{.status.phase}')"
    logs="$(kc -n "$ns" logs "k8s-auth-check-$name" 2>&1 || true)"
    if [[ "$phase" != Succeeded ]]; then
      say "FAIL    pod $ns/k8s-auth-check-$name is $phase: $(head -n 5 <<<"$logs")"
      fail=1
      continue
    fi
    # shellcheck disable=SC2086
    judge "$name" "$nsa" "$logs" $rest || fail=1
  done 3<<<"$CHECK_PODS"

  [[ $fail -eq 0 ]] || die "auth/$AUTH_PATH doesn't behave as it should; see FAIL above"
  say "ok      auth/$AUTH_PATH: right ServiceAccount, namespace and audience log in; everything else is refused"
}

case "${1:-}" in
  apply) apply ;;
  check) check ;;
  *) die "usage: $0 apply|check" ;;
esac
