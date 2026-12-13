# A team's own runner image: the base image plus the team's image.sh.
packer {
  required_plugins {
    googlecompute = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/googlecompute"
    }
  }
}

variable "team" { type = string }
variable "project" { type = string }
variable "zone" { type = string }
variable "machine_type" { type = string }
variable "disk_type" { type = string }
variable "base" {
  type    = string
  default = "fxa-dev-base"
}
# The image family; empty means fxa-dev-<team>. A build on the core base takes its own family, so the live runners keep theirs.
variable "family" {
  type    = string
  default = ""
}
variable "disk_size_gb" {
  type    = number
  default = 50
}

source "googlecompute" "team" {
  project_id              = var.project
  zone                    = var.zone
  machine_type            = var.machine_type
  source_image_family     = var.base
  source_image_project_id = [var.project]
  disk_type               = var.disk_type
  disk_size               = var.disk_size_gb
  image_name              = "${var.family != "" ? var.family : "fxa-dev-${var.team}"}-${formatdate("YYYYMMDD-hhmm", timestamp())}"
  image_family            = var.family != "" ? var.family : "fxa-dev-${var.team}"
  ssh_username            = "packer"
  network                 = "fxa-sandbox"
  subnetwork              = "fxa-sandbox"
  omit_external_ip        = true
  use_internal_ip         = true
  use_iap                 = true
}

build {
  sources = ["source.googlecompute.team"]

  provisioner "shell" {
    inline = ["mkdir -p /tmp/team-image"]
  }

  provisioner "file" {
    source      = "${path.root}/../profiles/${var.team}/"
    destination = "/tmp/team-image"
  }

  provisioner "shell" {
    inline = ["sudo bash /tmp/team-image/image.sh", "sudo rm -rf /tmp/team-image"]
  }
}
