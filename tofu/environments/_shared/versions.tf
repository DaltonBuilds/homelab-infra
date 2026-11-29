# HOMELAB-77: shared by every environment through a symlink, so one edit pins them all.
# Each environment commits its own .terraform.lock.hcl.
terraform {
  required_version = "~> 1.13.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.124.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.14.0"
    }
  }
}
