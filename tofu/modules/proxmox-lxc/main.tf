# HOMELAB-128 (ADR-015): one unprivileged LXC from a staged Proxmox template. The container
# counterpart of modules/proxmox-vm: fixed MAC, static address, the admin key for root (LXC
# templates have no cloud-init user), and data on mount points that are datasets of their own.
terraform {
  required_providers {
    proxmox = {
      source = "bpg/proxmox"
    }
  }
}

resource "proxmox_virtual_environment_container" "this" {
  description = coalesce(var.description, "Managed by homelab-infra tofu/ (tofu/guests.yaml, environment ${var.environment}).")
  node_name   = var.node
  vm_id       = var.vm_id
  # No tags, for the same reason as the VMs: a pool-scoped token can't set them at create.
  pool_id = var.pool

  unprivileged  = true
  start_on_boot = true
  started       = true

  # systemd in Ubuntu 26.04 needs nesting for its own namespaces (Proxmox's default for new
  # unprivileged containers). Nothing else: no keyctl, fuse, mknod or extra mounts.
  features {
    nesting = true
  }

  cpu {
    cores = var.cores
  }

  memory {
    dedicated = var.memory_mb
    swap      = var.swap_mb
  }

  disk {
    datastore_id = var.datastore
    size         = var.disk_gb
  }

  dynamic "mount_point" {
    for_each = var.mount_points
    content {
      volume = var.datastore
      size   = "${mount_point.value.size_gb}G"
      path   = mount_point.value.path
      backup = true
    }
  }

  network_interface {
    name        = "eth0"
    bridge      = var.bridge
    vlan_id     = var.vlan
    mac_address = upper(var.mac)
    firewall    = true
  }

  operating_system {
    template_file_id = var.template_file_id
    type             = "ubuntu"
  }

  initialization {
    hostname = var.name

    dns {
      domain  = var.domain
      servers = [var.gateway]
    }

    ip_config {
      ipv4 {
        address = "${var.address}/${var.address_prefix}"
        gateway = var.gateway
      }
    }

    user_account {
      keys = [trimspace(var.admin_ssh_public_key)]
    }
  }

  # Recreating the container would destroy its mount points, and with them the data.
  lifecycle {
    prevent_destroy = true
  }
}
