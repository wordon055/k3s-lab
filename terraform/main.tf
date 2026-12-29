terraform {
  required_version = ">= 1.6"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.127.0"
    }
  }
}

variable "endpoint" { type = string }
variable "node" { type = string }
variable "storage" { type = string }
variable "bridge" { type = string }
variable "gateway" { type = string }

variable "template_id" {
  type    = number
  default = 9000
}

variable "vlan" {
  type    = number
  default = null
}

variable "dns" {
  type    = list(string)
  default = ["1.1.1.1", "8.8.8.8"]
}

# name => address with prefix
variable "vms" {
  type = map(string)
}

# The token comes from the environment variable PROXMOX_VE_API_TOKEN, never from a file here.
provider "proxmox" {
  endpoint = var.endpoint
  insecure = true # lab: self-signed certificate
}

resource "proxmox_virtual_environment_vm" "k3s" {
  for_each = var.vms

  name            = each.key
  node_name       = var.node
  pool_id         = "lab"
  stop_on_destroy = true # no guest agent in the template

  clone {
    vm_id        = var.template_id
    full         = true
    datastore_id = var.storage
  }

  agent {
    enabled = false
  }

  cpu {
    cores = 2
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = 4096
  }

  disk {
    datastore_id = var.storage
    interface    = "scsi0"
    size         = 40
    discard      = "on"
  }

  network_device {
    bridge  = var.bridge
    vlan_id = var.vlan
  }

  initialization {
    datastore_id = var.storage

    dns {
      servers = var.dns
    }

    ip_config {
      ipv4 {
        address = each.value
        gateway = var.gateway
      }
    }

    user_account {
      username = "ubuntu"
      keys     = [trimspace(file(pathexpand("~/.ssh/id_ed25519.pub")))]
    }
  }
}

output "vms" {
  value = { for name, addr in var.vms : name => split("/", addr)[0] }
}
