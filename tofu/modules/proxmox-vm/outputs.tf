output "vm_id" {
  value = proxmox_virtual_environment_vm.this.vm_id
}

output "name" {
  value = proxmox_virtual_environment_vm.this.name
}

output "node" {
  value = proxmox_virtual_environment_vm.this.node_name
}

# What the guest agent reports, by interface. The configured address is in tofu/guests.yaml.
output "ipv4_addresses" {
  value = proxmox_virtual_environment_vm.this.ipv4_addresses
}
