# HOMELAB-77: state and saved plans are encrypted, and OpenTofu refuses to write either in
# plain text (enforced). The passphrase comes from pass through tofu/tofu.sh as
# TF_VAR_state_passphrase; it is never in a file. Losing it makes the state unreadable;
# the VMs themselves are unaffected and can be imported again.
terraform {
  encryption {
    key_provider "pbkdf2" "state" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "state" {
      keys = key_provider.pbkdf2.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}

variable "state_passphrase" {
  description = "State encryption passphrase, from pass homelab/tofu/state-passphrase (tofu/tofu.sh)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 32
    error_message = "The state passphrase must be at least 32 characters; create it with tofu/tofu.sh passphrase-init."
  }
}
