# HOMELAB-107 (Phase 2.2): External Secrets Operator on homelab-prod, through the eso role on
# auth/k8s-homelab-prod. Reads the cluster's KV prefix and nothing else. Listing metadata lets
# ExternalSecret dataFrom.find work under the prefix.
path "secret/data/k8s/homelab-prod/*" {
  capabilities = ["read"]
}

path "secret/metadata/k8s/homelab-prod/*" {
  capabilities = ["read", "list"]
}
