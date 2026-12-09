# HOMELAB-107 (Phase 2.2): cert-manager on homelab-prod, through the cert-manager role on
# auth/k8s-homelab-prod. Signs CSRs with the homelab-prod consumer role only
# (pki/openbao-pki.sh, HOMELAB-111). No issue: cert-manager generates keys in the cluster, so OpenBao never sees them.
path "pki_int/sign/homelab-prod-ingress" {
  capabilities = ["create", "update"]
}
