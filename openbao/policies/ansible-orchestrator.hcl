# HOMELAB-65: Ansible reads OS-level secrets (for example the RKE2 join token) and nothing else.
# The guide's pki_int/issue/internal-services grant is left out: no fast-path play issues
# certificates. ssh/creds/otp-baremetal joins when Phase 0.9/1.6 resume (HOMELAB-60).
path "secret/data/ansible/*" {
  capabilities = ["read"]
}
