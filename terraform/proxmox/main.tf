terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.66.3"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
  }
}

############################################################
# Configure Proxmox provider connection
############################################################
provider "proxmox" {
  endpoint  = var.proxmox_endpoint
  api_token = var.proxmox_api_token
  insecure  = var.proxmox_insecure

  ############################################################
  # SSH is required for uploading cloud-init snippet files.
  # Use an explicit private key (no ssh-agent dependency).
  ############################################################
  ssh {
    agent       = false
    username    = var.proxmox_ssh_username
    private_key = file(pathexpand(var.proxmox_ssh_private_key_file))
  }
}

############################################################
# Render cloud-init user-data with Terraform variables
# Each VM gets its own rendered template (unique hostname).
############################################################
locals {
  rendered_user_data = {
    for i in range(var.vm_count) :
    i => templatefile("${path.module}/../../cloud-init/user-data", {
      ssh_public_key = var.ssh_public_key
      vm_username    = var.vm_username
      vm_hostname    = "${var.vm_name_prefix}-${i + 1}"
      vm_swap_size        = var.vm_swap_size
      timezone            = var.timezone
      rhel_activation_key = var.rhel_activation_key
      rhel_org_id         = var.rhel_org_id
      tailscale_auth_key  = ""
    })
  }
}

############################################################
# Upload a locally downloaded Ubuntu cloud image (stored as
# 'iso' content; attached to the VM disk via file_id below)
############################################################
resource "proxmox_virtual_environment_file" "ubuntu_cloud_image" {
  node_name    = var.target_node
  datastore_id = var.image_datastore_id
  content_type = "iso"

  source_file {
    path      = var.source_image_path   # file on the node's disk (source)
    file_name = var.imported_image_name  # name inside the datastore (destination, .img)
  }
}

############################################################
# Upload rendered cloud-init user-data as a snippet per VM
############################################################
resource "proxmox_virtual_environment_file" "user_data" {
  count = var.vm_count

  node_name    = var.target_node
  datastore_id = var.snippet_datastore_id
  content_type = "snippets"

  source_raw {
    data      = local.rendered_user_data[count.index]
    file_name = "${var.vm_name_prefix}-${count.index + 1}-user-data.yaml"
  }
}

############################################################
# Create and configure Proxmox virtual machines
############################################################
resource "proxmox_virtual_environment_vm" "ubuntu_vm" {
  count = var.vm_count

  name      = "${var.vm_name_prefix}-${count.index + 1}"
  vm_id     = var.vm_id_start != null ? var.vm_id_start + count.index : null
  node_name = var.target_node

  ############################################################
  # Expose host CPU features directly to guest
  ############################################################
  cpu {
    cores = var.vm_vcpu
    type  = "host"
  }

  ############################################################
  # Memory allocation
  ############################################################
  memory {
    dedicated = var.vm_memory
  }

  ############################################################
  # Build the root disk from the uploaded cloud image
  ############################################################
  disk {
    datastore_id = var.datastore_id
    file_id      = proxmox_virtual_environment_file.ubuntu_cloud_image.id
    interface    = "scsi0"
    size         = var.vm_disk_size
  }

  ############################################################
  # Attach VM network interface to host bridge
  ############################################################
  network_device {
    bridge = var.bridge_name
  }

  ############################################################
  # Attach rendered cloud-init user-data and request DHCP
  ############################################################
  initialization {
    datastore_id      = var.datastore_id
    user_data_file_id = proxmox_virtual_environment_file.user_data[count.index].id

    ip_config {
      ipv4 {
        address = "dhcp"
      }
    }
  }

  ############################################################
  # Enable QEMU guest agent reporting
  ############################################################
  agent {
    enabled = true
    timeout = "5m"
  }

  ############################################################
  # Enable serial console (required by Ubuntu cloud images)
  ############################################################
  serial_device {}

  ############################################################
  # Use serial as the VGA display for console access
  ############################################################
  vga {
    type = "serial0"
  }
}

############################################################
# Auto-unregister RHEL subscription before VM is destroyed.
# Strictly runs ONLY if rhel_activation_key is provided.
# Skipped entirely for Ubuntu/CentOS (count = 0).
############################################################
resource "null_resource" "rhel_unregister" {
  # Only create this resource if RHEL subscription is configured
  count = var.rhel_activation_key != "" ? var.vm_count : 0

  triggers = {
    vm_id       = proxmox_virtual_environment_vm.ubuntu_vm[count.index].id
    vm_ip       = try([for ip in flatten(proxmox_virtual_environment_vm.ubuntu_vm[count.index].ipv4_addresses) : ip if !startswith(ip, "127.")][0], "127.0.0.1")
    username    = var.vm_username
    private_key = file(pathexpand(var.proxmox_ssh_private_key_file))
  }

  connection {
    type        = "ssh"
    user        = self.triggers.username
    private_key = self.triggers.private_key
    host        = self.triggers.vm_ip
    timeout     = "30s"
  }

  provisioner "remote-exec" {
    when       = destroy
    on_failure = continue
    inline = [
      "sudo subscription-manager unregister || true"
    ]
  }
}

