# HOMELAB-77/78: providers authenticate through OpenBao. tofu/tofu.sh logs in with the
# terraform AppRole (credentials from pass) and passes VAULT_ADDR, VAULT_CACERT and a
# short-lived VAULT_TOKEN in the environment only.
provider "vault" {
  # The AppRole's token can't create child tokens (default policy), and doesn't need to:
  # it lives an hour and tofu.sh revokes it on exit.
  skip_child_token = true
}

# Proxmox endpoint and API token (HOMELAB-78 seeds them). Ephemeral: read at run time,
# never written to state or plans.
ephemeral "vault_kv_secret_v2" "proxmox" {
  mount = "secret"
  name  = "terraform/proxmox"
}

provider "proxmox" {
  endpoint  = ephemeral.vault_kv_secret_v2.proxmox.data["endpoint"]
  api_token = ephemeral.vault_kv_secret_v2.proxmox.data["api_token"]
}
