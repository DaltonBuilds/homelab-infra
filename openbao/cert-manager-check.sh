#!/usr/bin/env bash
# HOMELAB-111 (Phase 2.4): end-to-end test of cert-manager on homelab-prod with
# ClusterIssuer/openbao-internal (homelab-gitops infrastructure/*/cert-manager).
#
#   openbao/cert-manager-check.sh
#
# 1. cert-manager's HelmRelease is Ready, ClusterIssuer/openbao-internal is Ready, and its
#    caBundle is pki/homelab-root-ca.crt.
# 2. In a scratch namespace, a Certificate for check.prod.homelab.internal and
#    *.prod.homelab.internal (ECDSA P-256, 1h, renewBefore 58m) is issued. Its leaf chains to
#    pki/homelab-root-ca.crt through pki/homelab-intermediate-2026.crt, carries exactly those
#    names and lives about an hour.
# 3. cert-manager renews it on its own after about two minutes: a new revision, a new serial
#    and a new key, and the new leaf chains to the root too.
# 4. Certificates OpenBao's homelab-prod-ingress role must refuse: vault.homelab.internal,
#    a name outside prod.homelab.internal, and an RSA key. Each CertificateRequest fails
#    with OpenBao's reason, and no Secret is written.
# 5. Deletes the namespace.
#
# Needs only kubectl and openssl, so it works over Tailscale too. Only tls.crt (public) is
# read from the cluster, never a private key. macOS date(1) parses the certificate dates.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="homelab-prod"
K8S_KUBECONFIG="${K8S_KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
ROOT_CA_CERT="$ROOT_DIR/pki/homelab-root-ca.crt"
INT_CERT="$ROOT_DIR/pki/homelab-intermediate-2026.crt"
CM_NS="cert-manager"
ISSUER="openbao-internal"
CHECK_NS="cert-manager-check"
CHECK_LABEL="homelab.internal/created-by=cert-manager-check"
NAMES="check.prod.homelab.internal *.prod.homelab.internal"
# cert-manager's minimum duration is 1h; renewBefore 58m renews about two minutes after issue.
DURATION="1h"
RENEW_BEFORE="58m"
ISSUE_TIMEOUT="${ISSUE_TIMEOUT:-90}"
RENEW_TIMEOUT="${RENEW_TIMEOUT:-300}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
kc() { (cd "$ROOT_DIR" && KUBECONFIG="$K8S_KUBECONFIG" mise exec -- kubectl --context "$CLUSTER" "$@"); }
sha() { shasum -a 256 | awk '{print $1}'; }

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  kc delete namespace "$CHECK_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# --- 1. cert-manager and the issuer ------------------------------------------------------

check_issuer() {
  local ready bundle_hash ca_hash
  kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (K8S_KUBECONFIG=$K8S_KUBECONFIG)"
  ready="$(kc -n "$CM_NS" get helmrelease cert-manager \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.spec.chart.spec.version}' 2>/dev/null)" \
    || die "no HelmRelease $CM_NS/cert-manager; has Flux applied homelab-gitops infrastructure/controllers/cert-manager?"
  [[ "${ready%% *}" == True ]] || die "HelmRelease $CM_NS/cert-manager isn't Ready: $ready"
  say "ok      HelmRelease $CM_NS/cert-manager Ready (chart ${ready#* })"

  bundle_hash="$(kc get clusterissuer "$ISSUER" -o jsonpath='{.spec.vault.caBundle}' | base64 -d \
    | openssl x509 -outform der | sha)" \
    || die "no ClusterIssuer $ISSUER, or its caBundle isn't a certificate; has Flux applied homelab-gitops infrastructure/configs/cert-manager?"
  ca_hash="$(openssl x509 -in "$ROOT_CA_CERT" -outform der | sha)"
  [[ "$bundle_hash" == "$ca_hash" ]] \
    || die "ClusterIssuer $ISSUER's caBundle isn't pki/homelab-root-ca.crt (sha256 $bundle_hash, want $ca_hash)"
  say "ok      ClusterIssuer $ISSUER's caBundle is pki/homelab-root-ca.crt"

  ready="$(kc get clusterissuer "$ISSUER" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}')"
  [[ "${ready%% *}" == True ]] || die "ClusterIssuer $ISSUER isn't Ready: $ready"
  say "ok      ClusterIssuer $ISSUER Ready (${ready#* })"
}

# --- 2-4. Certificates -------------------------------------------------------------------

# certificate NAME ALGORITHM SIZE DNSNAME...
certificate() {
  local name="$1" alg="$2" size="$3"
  shift 3
  jq -n --arg name "$name" --arg ns "$CHECK_NS" --arg issuer "$ISSUER" --arg alg "$alg" \
    --argjson size "$size" --arg duration "$DURATION" --arg renew "$RENEW_BEFORE" '{
    apiVersion: "cert-manager.io/v1", kind: "Certificate",
    metadata: {name: $name, namespace: $ns},
    spec: {
      secretName: ($name + "-tls"),
      dnsNames: $ARGS.positional,
      duration: $duration, renewBefore: $renew,
      privateKey: {algorithm: $alg, size: $size, rotationPolicy: "Always"},
      issuerRef: {group: "cert-manager.io", kind: "ClusterIssuer", name: $issuer}
    }}' --args "$@"
}

cert_field() { kc -n "$CHECK_NS" get certificate "$1" -o jsonpath="$2" 2>/dev/null || true; }

# The Secret's tls.crt: the leaf first, then the chain cert-manager got from OpenBao.
write_chain() { kc -n "$CHECK_NS" get secret "$1-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d >"$2"; }
# The leaf's public key, hashed: proves rotationPolicy Always made a new key.
key_id() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform der | sha; }

# Check the leaf in FILE: chains to the committed root through the committed intermediate,
# P-256, the expected names, about DURATION long. Prints its serial.
check_leaf() {
  local file="$1" leaf="$TMP/leaf.pem" sans want start end life
  openssl x509 -in "$file" -out "$leaf"
  openssl verify -CAfile "$ROOT_CA_CERT" -untrusted "$INT_CERT" "$leaf" >/dev/null \
    || die "the issued certificate doesn't chain to pki/homelab-root-ca.crt"
  # tls.crt must carry the intermediate, or clients that trust only the root can't build the chain.
  openssl crl2pkcs7 -nocrl -certfile "$file" | openssl pkcs7 -print_certs -noout | grep -q 'subject=.*Homelab Intermediate CA' \
    || die "tls.crt doesn't include the intermediate"
  openssl x509 -in "$leaf" -noout -text | grep -q 'NIST CURVE: P-256' || die "the key isn't P-256"
  sans="$(openssl x509 -in "$leaf" -noout -ext subjectAltName | tail -n +2 | tr -d ' ' | tr ',' '\n' | sed 's/^DNS://' | sort | paste -sd' ' -)"
  want="$(tr ' ' '\n' <<<"$NAMES" | sort | paste -sd' ' -)"
  [[ "$sans" == "$want" ]] || die "SANs are [$sans], want [$want]"
  # OpenBao backdates notBefore by 30s, so allow a minute either side of the hour.
  start="$(date -j -u -f '%b %e %T %Y %Z' "$(openssl x509 -in "$leaf" -noout -startdate | cut -d= -f2)" +%s)"
  end="$(date -j -u -f '%b %e %T %Y %Z' "$(openssl x509 -in "$leaf" -noout -enddate | cut -d= -f2)" +%s)"
  life=$((end - start))
  ((life >= 3540 && life <= 3660)) || die "the certificate lives ${life}s, want about 3600s"
  say "ok      leaf chains to the root via homelab-intermediate-2026; P-256; SANs [$sans]; ${life}s"
  openssl x509 -in "$leaf" -noout -serial | cut -d= -f2
}

check_issue_and_renew() {
  local i ready rev serial1 serial2 key1 key2 renewal
  kc delete namespace "$CHECK_NS" --ignore-not-found --wait=true >/dev/null
  kc create namespace "$CHECK_NS" >/dev/null
  kc label namespace "$CHECK_NS" "$CHECK_LABEL" >/dev/null

  # shellcheck disable=SC2086  # NAMES is a word list on purpose
  certificate check ECDSA 256 $NAMES | kc apply -f - >/dev/null
  certificate vault ECDSA 256 vault.homelab.internal | kc apply -f - >/dev/null
  certificate outside ECDSA 256 grafana.homelab.internal | kc apply -f - >/dev/null
  certificate rsa RSA 2048 rsa.prod.homelab.internal | kc apply -f - >/dev/null
  say "applied Certificates check, vault, outside, rsa in $CHECK_NS"

  for ((i = 0; i < ISSUE_TIMEOUT; i += 2)); do
    ready="$(cert_field check '{.status.conditions[?(@.type=="Ready")].status}')"
    [[ "$ready" == True ]] && break
    sleep 2
  done
  [[ "$ready" == True ]] || die "Certificate check isn't Ready after ${ISSUE_TIMEOUT}s: $(cert_field check '{.status.conditions}')"
  write_chain check "$TMP/chain1.pem"
  serial1="$(check_leaf "$TMP/chain1.pem")"
  key1="$(key_id "$TMP/chain1.pem")"
  renewal="$(cert_field check '{.status.renewalTime}')"
  say "ok      Certificate check issued: revision $(cert_field check '{.status.revision}'), serial $serial1"
  say "        renewal due $renewal; waiting up to ${RENEW_TIMEOUT}s"

  for ((i = 0; i < RENEW_TIMEOUT; i += 5)); do
    rev="$(cert_field check '{.status.revision}')"
    ready="$(cert_field check '{.status.conditions[?(@.type=="Ready")].status}')"
    [[ "${rev:-1}" -ge 2 && "$ready" == True ]] && break
    sleep 5
  done
  [[ "${rev:-1}" -ge 2 && "$ready" == True ]] \
    || die "Certificate check wasn't renewed within ${RENEW_TIMEOUT}s (revision ${rev:-?}, Ready $ready)"
  write_chain check "$TMP/chain2.pem"
  serial2="$(check_leaf "$TMP/chain2.pem")"
  key2="$(key_id "$TMP/chain2.pem")"
  [[ "$serial2" != "$serial1" ]] || die "revision $rev has the same serial as revision 1"
  [[ "$key2" != "$key1" ]] || die "revision $rev reused the key (rotationPolicy Always)"
  say "ok      Certificate check renewed on its own: revision $rev, serial $serial2, new key"
}

# The newest CertificateRequest for a Certificate must fail with WANT (an ERE) in its message,
# and the Certificate's Secret must not exist.
check_refused() {
  local name="$1" what="$2" want="$3" i c msg
  for ((i = 0; i < ISSUE_TIMEOUT; i += 2)); do
    c="$(kc -n "$CHECK_NS" get certificaterequest -o json \
      | jq -r --arg n "$name" '[.items[] | select(.metadata.annotations["cert-manager.io/certificate-name"] == $n)]
          | sort_by(.metadata.creationTimestamp) | last // empty
          | (.status.conditions // [])[] | select(.type == "Ready") | "\(.reason)|\(.message)"')"
    [[ "${c%%|*}" == Failed ]] && break
    sleep 2
  done
  [[ "${c%%|*}" == Failed ]] || die "the CertificateRequest for $name ($what) hasn't failed after ${ISSUE_TIMEOUT}s: ${c:-none yet}"
  msg="$(tr '\n\t' '  ' <<<"${c#*|}")"
  grep -Eqi "$want" <<<"$msg" || die "the CertificateRequest for $name ($what) failed for another reason: $(head -c 400 <<<"$msg")"
  if kc -n "$CHECK_NS" get secret "$name-tls" >/dev/null 2>&1; then die "Secret $CHECK_NS/$name-tls exists; it shouldn't"; fi
  say "ok      refused $what"
  say "        $(head -c 300 <<<"$msg")"
}

check_issuer
check_issue_and_renew
check_refused vault "vault.homelab.internal" "not allowed by this role"
check_refused outside "grafana.homelab.internal (outside prod.homelab.internal)" "not allowed by this role"
check_refused rsa "an RSA key" "role requires keys of type ec|key type"
say "ok      cert-manager on $CLUSTER: $ISSUER issues *.prod.homelab.internal from pki_int, renews, refuses other names and RSA"
