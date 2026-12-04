#!/usr/bin/env bash
# HOMELAB-99: kubectl exec credential plugin. Reads a cluster's admin client certificate
# and key from pass and hands them to kubectl as an ExecCredential on stdout.
#
#   kube/pass-credential.sh CLUSTER
#
# ~/.kube/CLUSTER.yaml (written by ansible/playbooks/kubeconfig.yaml) names this script in
# its user's exec block, so that file holds no secret. kubectl runs it when it needs
# credentials; don't run it in a terminal, which would print the key.
set -euo pipefail

die() { echo "pass-credential: $*" >&2; exit 1; }

[[ $# -eq 1 && "$1" =~ ^[a-z0-9-]+$ ]] || die "usage: $0 CLUSTER"
[[ -t 1 ]] && die "refusing to print a credential to a terminal; kubectl runs this"

# The entry is the kubeconfig as JSON, so jq (macOS ships it) reads it without a YAML parser.
pass show "homelab/kubeconfig/$1" | jq -e '
  .users
  | if length == 1 then .[0].user else error("expected exactly one user") end
  | {
      apiVersion: "client.authentication.k8s.io/v1",
      kind: "ExecCredential",
      status: {
        clientCertificateData: (.["client-certificate-data"] | @base64d),
        clientKeyData: (.["client-key-data"] | @base64d)
      }
    }' \
  || die "can't read a client certificate from homelab/kubeconfig/$1; run ansible/playbooks/kubeconfig.yaml"
