variable "name" {
  description = "Hostname, the key in tofu/guests.yaml."
  type        = string
}

variable "environment" {
  description = "The tofu/environments directory that owns the container."
  type        = string
}

variable "description" {
  description = "Proxmox description; defaults to a managed-by note."
  type        = string
  default     = null
}

variable "node" {
  type = string
}

variable "vm_id" {
  type = number
}

variable "pool" {
  description = "Proxmox pool; tofu@pve's rights are scoped to it."
  type        = string
  default     = "tofu"
}

variable "mac" {
  type = string
}

variable "vlan" {
  description = "VLAN tag, or null for the native VLAN."
  type        = number
  default     = null
}

variable "address" {
  type = string
}

variable "address_prefix" {
  type    = number
  default = 24
}

variable "gateway" {
  description = "Default gateway, also the resolver (UniFi)."
  type        = string
}

variable "cores" {
  type = number
}

variable "memory_mb" {
  description = "Memory limit: a ceiling, not a reservation."
  type        = number
}

variable "swap_mb" {
  type    = number
  default = 0
}

variable "disk_gb" {
  description = "Root filesystem size."
  type        = number
}

variable "mount_points" {
  description = "Data volumes, each a dataset of its own on the datastore: {path, size_gb}."
  type = list(object({
    path    = string
    size_gb = number
  }))
  default = []
}

variable "template_file_id" {
  description = "Staged template, local:vztmpl/<file> (pve-guest-assets.yaml)."
  type        = string
}

variable "datastore" {
  type = string
}

variable "bridge" {
  type = string
}

variable "domain" {
  type = string
}

variable "admin_ssh_public_key" {
  description = "Installed for root: the template has no other user."
  type        = string
}
