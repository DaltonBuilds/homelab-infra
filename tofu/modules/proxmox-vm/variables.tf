variable "name" {
  description = "Guest name and hostname (the FQDN adds var.domain)."
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.name))
    error_message = "Use a lowercase hostname: letters, digits and dashes."
  }
}

variable "node" {
  description = "PVE node that runs the guest."
  type        = string
}

variable "vm_id" {
  description = "Guest ID. See tofu/guests.yaml for the ranges."
  type        = number
  validation {
    # Ansible-created guests (bgp-01/02, ts-router-01, ts-exit-01, vault-01..03) until HOMELAB-86.
    condition     = !contains([100, 102, 110, 111, 120, 121, 122], var.vm_id) && var.vm_id >= 130 && var.vm_id <= 999
    error_message = "Guest IDs 100, 102, 110, 111 and 120-122 belong to Ansible-created guests; use 130-999."
  }
}

variable "mac" {
  description = "NIC MAC address; the guest's network snippet matches it (HOMELAB-25)."
  type        = string
  validation {
    condition     = can(regex("^(?i)bc:24:11(:[0-9a-f]{2}){3}$", var.mac))
    error_message = "Use Proxmox's OUI: BC:24:11:xx:xx:xx."
  }
}

variable "vlan" {
  description = "VLAN tag on the bridge; null for the untagged (native, VLAN 40) network."
  type        = number
  default     = null
}

variable "cores" {
  type = number
}

variable "cpu_type" {
  description = "QEMU CPU model. The default is the portable baseline; a guest that runs native toolchains needing AVX2 can ask for x86-64-v3."
  type        = string
  default     = "x86-64-v2-AES"
}

variable "memory_mb" {
  description = "Fixed memory: no ballooning."
  type        = number
}

variable "disk_gb" {
  description = "Boot disk size; the imported image is grown to it."
  type        = number
}

variable "data_disks_gb" {
  description = "Extra disks (scsi1, scsi2, ...) by size."
  type        = list(number)
  default     = []
}

variable "image_file_id" {
  description = "Staged cloud image, e.g. local:import/<file>.qcow2 (pve-guest-assets.yaml)."
  type        = string
}

variable "network_data_file_id" {
  description = "The guest's network snippet, e.g. local:snippets/<name>-network.yaml."
  type        = string
}

variable "vendor_data_file_id" {
  description = "Shared vendor snippet that installs the guest agent."
  type        = string
}

variable "admin_user" {
  type = string
}

variable "admin_ssh_public_key" {
  description = "Public key only; no password is set, so cloud-init locks the account password."
  type        = string
}

variable "domain" {
  type = string
}

variable "datastore" {
  type    = string
  default = "local-lvm"
}

variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "pool" {
  description = "Proxmox pool; the OpenTofu token only has rights inside it."
  type        = string
  default     = "tofu"
}

variable "environment" {
  description = "The tofu/environments directory that owns the guest; shown in its description."
  type        = string
}

variable "description" {
  type    = string
  default = ""
}
