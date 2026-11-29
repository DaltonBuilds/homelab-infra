# HOMELAB-65: OpenTofu reads its inputs (Proxmox API token, cloud-init) and nothing else.
# ssh/creds/otp-baremetal joins when Phase 0.9/1.6 resume (HOMELAB-60).
path "secret/data/terraform/*" {
  capabilities = ["read"]
}
