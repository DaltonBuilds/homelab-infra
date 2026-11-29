# HOMELAB-82: one guest from the staged cloud image, the same shape as the OpenBao VMs
# (vault_vm): virtio-scsi-single, a serial console, fixed memory and the guest agent.
terraform {
  required_providers {
    proxmox = {
      source = "bpg/proxmox"
    }
  }
}

resource "proxmox_virtual_environment_vm" "this" {
  name        = var.name
  description = coalesce(var.description, "Managed by homelab-infra tofu/ (tofu/guests.yaml, environment ${var.environment}).")
  node_name   = var.node
  vm_id       = var.vm_id
  # No tags: Proxmox checks tag permission on /vms/<id> before it adds a new guest to its
  # pool (GuestHelpers::assert_tag_permissions), so a pool-scoped token can't set tags at
  # create. Pool membership and the description mark the guest as OpenTofu's.
  pool_id = var.pool

  on_boot = true
  started = true
  # A guest without a working agent can't shut down cleanly; destroy shouldn't hang on it.
  stop_on_destroy = true

  operating_system {
    type = "l26"
  }

  cpu {
    cores = var.cores
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = var.memory_mb
    floating  = 0
  }

  scsi_hardware = "virtio-scsi-single"
  boot_order    = ["scsi0"]

  disk {
    interface    = "scsi0"
    datastore_id = var.datastore
    import_from  = var.image_file_id
    size         = var.disk_gb
    file_format  = "raw"
    iothread     = true
    discard      = "on"
  }

  dynamic "disk" {
    for_each = var.data_disks_gb
    content {
      interface    = "scsi${disk.key + 1}"
      datastore_id = var.datastore
      size         = disk.value
      file_format  = "raw"
      iothread     = true
      discard      = "on"
    }
  }

  network_device {
    bridge      = var.bridge
    vlan_id     = var.vlan
    mac_address = upper(var.mac)
    model       = "virtio"
    firewall    = true
  }

  # Network and vendor data come from snippets on the node (pve-guest-assets.yaml); the
  # user data Proxmox generates sets the user, the key and the FQDN (from the domain).
  initialization {
    datastore_id         = var.datastore
    interface            = "ide2"
    network_data_file_id = var.network_data_file_id
    vendor_data_file_id  = var.vendor_data_file_id
    upgrade              = false

    dns {
      domain = var.domain
    }

    user_account {
      username = var.admin_user
      keys     = [trimspace(var.admin_ssh_public_key)]
    }
  }

  agent {
    enabled = true
    # First boot installs the agent from the network (vendor snippet).
    timeout = "15m"
  }

  serial_device {
    device = "socket"
  }

  vga {
    type = "serial0"
  }
}
