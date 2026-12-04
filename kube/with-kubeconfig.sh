#!/usr/bin/env bash
# HOMELAB-99: run one command with a cluster's kubeconfig from pass.
#
#   kube/with-kubeconfig.sh CLUSTER -- COMMAND [ARGS...]
#   kube/with-kubeconfig.sh homelab-prod -- kubectl --context homelab-prod get nodes
#   kube/with-kubeconfig.sh homelab-prod -- k9s
#
# Decrypts pass entry homelab/kubeconfig/CLUSTER into a private temporary file (0600, in a
# 0700 directory), exports KUBECONFIG to COMMAND only, and deletes the file when COMMAND
# exits. ansible/playbooks/kubeconfig.yaml fills the entry. Nothing is printed. For everyday
# use, ~/.kube/homelab-prod.yaml with kube/pass-credential.sh needs no wrapper.
set -euo pipefail
umask 077

die() { echo "error: $*" >&2; exit 1; }

[[ $# -ge 3 && "$2" == "--" ]] || die "usage: $0 CLUSTER -- COMMAND [ARGS...]"
CLUSTER="$1"
shift 2
[[ "$CLUSTER" =~ ^[a-z0-9-]+$ ]] || die "bad cluster name $CLUSTER"

DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass show "homelab/kubeconfig/$CLUSTER" >"$DIR/config" \
  || die "can't read homelab/kubeconfig/$CLUSTER from pass; run ansible/playbooks/kubeconfig.yaml"
[[ -s "$DIR/config" ]] || die "homelab/kubeconfig/$CLUSTER is empty"

export KUBECONFIG="$DIR/config"
"$@"
