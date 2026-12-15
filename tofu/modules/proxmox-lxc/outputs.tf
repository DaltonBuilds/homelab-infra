output "vm_id" {
  value = proxmox_virtual_environment_container.this.vm_id
}

output "node" {
  value = proxmox_virtual_environment_container.this.node_name
}

output "ipv4" {
  value = proxmox_virtual_environment_container.this.ipv4
}
