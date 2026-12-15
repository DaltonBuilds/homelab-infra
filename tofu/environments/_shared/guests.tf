# HOMELAB-82: every environment creates the guests in tofu/guests.yaml whose `environment`
# is this directory's name. Ansible (pve-guest-assets.yaml) stages each guest's image and
# snippets from the same file; run it first.
# HOMELAB-128: a guest with `kind: lxc` is an unprivileged container (modules/proxmox-lxc);
# every other guest is a VM.
locals {
  guest_spec     = yamldecode(file("${path.root}/../../guests.yaml"))
  guest_defaults = local.guest_spec.defaults
  environment    = basename(abspath(path.root))
  all_guests = {
    for name, g in local.guest_spec.guests : name => g if g.environment == local.environment
  }
  guests     = { for name, g in local.all_guests : name => g if try(g.kind, "vm") != "lxc" }
  containers = { for name, g in local.all_guests : name => g if try(g.kind, "vm") == "lxc" }
}

module "guest" {
  source   = "../../modules/proxmox-vm"
  for_each = local.guests

  name        = each.key
  environment = local.environment
  node        = each.value.node
  vm_id       = each.value.vm_id
  mac         = each.value.mac
  # VLAN 40 is native on the host ports: untagged.
  vlan          = each.value.vlan == 40 ? null : each.value.vlan
  cores         = each.value.cores
  cpu_type      = try(each.value.cpu_type, "x86-64-v2-AES")
  memory_mb     = each.value.memory_mb
  disk_gb       = each.value.disk_gb
  data_disks_gb = try(each.value.data_disks_gb, [])

  image_file_id        = "local:import/${local.guest_defaults.image.file}"
  network_data_file_id = "local:snippets/${each.key}-network.yaml"
  vendor_data_file_id  = "local:snippets/guest-agent-vendor.yaml"

  admin_user           = try(each.value.admin_user, local.guest_defaults.admin_user)
  admin_ssh_public_key = try(each.value.admin_ssh_public_key, local.guest_defaults.admin_ssh_public_key)
  domain               = try(each.value.domain, local.guest_defaults.domain)
  datastore            = try(each.value.datastore, local.guest_defaults.datastore)
  bridge               = try(each.value.bridge, local.guest_defaults.bridge)
}

module "container" {
  source   = "../../modules/proxmox-lxc"
  for_each = local.containers

  name           = each.key
  environment    = local.environment
  node           = each.value.node
  vm_id          = each.value.vm_id
  mac            = each.value.mac
  vlan           = each.value.vlan == 40 ? null : each.value.vlan
  address        = each.value.address
  address_prefix = local.guest_defaults.address_prefix
  gateway        = local.guest_defaults.gateway_by_vlan[tostring(each.value.vlan)]
  cores          = each.value.cores
  memory_mb      = each.value.memory_mb
  swap_mb        = try(each.value.swap_mb, 0)
  disk_gb        = each.value.disk_gb
  mount_points   = try(each.value.mount_points, [])

  template_file_id = "local:vztmpl/${local.guest_defaults.lxc_template.file}"

  admin_ssh_public_key = try(each.value.admin_ssh_public_key, local.guest_defaults.admin_ssh_public_key)
  domain               = try(each.value.domain, local.guest_defaults.domain)
  datastore            = try(each.value.datastore, local.guest_defaults.datastore)
  bridge               = try(each.value.bridge, local.guest_defaults.bridge)
}

output "containers" {
  value = {
    for name, m in module.container : name => {
      vm_id   = m.vm_id
      node    = m.node
      address = local.containers[name].address
    }
  }
}

output "guests" {
  value = {
    for name, m in module.guest : name => {
      vm_id   = m.vm_id
      node    = m.node
      address = local.guests[name].address
      # Whether the guest agent reports the configured address. Not the agent's full list:
      # on Kubernetes nodes it includes Cilium's pod-CIDR interfaces, which change whenever
      # a node restarts, so plans never came out clean (HOMELAB-100).
      agent_has_address = contains(flatten(m.ipv4_addresses), local.guests[name].address)
    }
  }
}
