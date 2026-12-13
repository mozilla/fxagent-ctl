# The core runner image: the OS, the agent user, Node, the agent CLIs and the browser libraries.
# No FxA stack. A team with no FxA stack builds its own image on this one (team.pkr.hcl, base=agent-core).
# The scripts are the FxA template's own: AGENT_IMAGE_KIND=core makes each one skip its FxA part.
packer {
  required_plugins {
    googlecompute = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/googlecompute"
    }
  }
}

variable "vm_name" {
  type    = string
  default = "agent-core"
}

variable "project" { type = string }
variable "zone" { type = string }
variable "machine_type" { type = string }
variable "disk_type" { type = string }
variable "disk_size_gb" {
  type    = number
  default = 50
}

source "googlecompute" "ubuntu" {
  project_id          = var.project
  zone                = var.zone
  machine_type        = var.machine_type
  source_image_family = "ubuntu-2404-lts-arm64"
  disk_type           = var.disk_type
  disk_size           = var.disk_size_gb
  image_name          = "${var.vm_name}-${formatdate("YYYYMMDD-hhmm", timestamp())}"
  image_family        = var.vm_name
  ssh_username        = "packer"
  network             = "fxa-sandbox"
  subnetwork          = "fxa-sandbox"
  omit_external_ip    = true
  use_internal_ip     = true
  use_iap             = true
}

build {
  sources = ["source.googlecompute.ubuntu"]

  provisioner "shell" {
    script            = "${path.root}/scripts/01-base.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/02-node.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/03b-toolchain.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/04-claude.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/05-proxy.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/06-agent-init.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/08-playwright.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  # The agent guide: the image build writes this file before packer runs.
  provisioner "file" {
    source      = "${path.root}/.vm-agent-guide.md"
    destination = "/tmp/vm-agent-guide.md"
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/10-agent-guide.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  provisioner "shell" {
    script            = "${path.root}/scripts/07-cleanup.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  # The same step as fxa-dev.pkr.hcl, so a team's image.sh finds the same user on either base.
  provisioner "shell" {
    execute_command = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      # UID 501 matches the macOS default user: VirtioFS maps ownership by UID, so the agent can write host-mounted files under /workspace.
      "useradd -m -s /bin/bash -u 501 agent",
      "passwd -l agent",
      "cat > /etc/sudoers.d/agent <<'SUDOERS'\nCmnd_Alias FXA_UNITS = /usr/bin/systemctl start mysql, /usr/bin/systemctl stop mysql, /usr/bin/systemctl restart mysql, /usr/bin/systemctl status mysql, /usr/bin/systemctl start redis-server, /usr/bin/systemctl stop redis-server, /usr/bin/systemctl restart redis-server, /usr/bin/systemctl status redis-server, /usr/bin/systemctl start firestore-emulator, /usr/bin/systemctl stop firestore-emulator, /usr/bin/systemctl restart firestore-emulator, /usr/bin/systemctl status firestore-emulator, /usr/bin/systemctl start goaws, /usr/bin/systemctl stop goaws, /usr/bin/systemctl restart goaws, /usr/bin/systemctl status goaws, /usr/bin/systemctl start syncserver, /usr/bin/systemctl stop syncserver, /usr/bin/systemctl restart syncserver, /usr/bin/systemctl status syncserver\nagent ALL=(ALL) NOPASSWD: FXA_UNITS\nagent ALL=(ALL) NOPASSWD: /usr/bin/tee /etc/hosts\nSUDOERS",
      "chmod 440 /etc/sudoers.d/agent",
      "mkdir -p /home/agent/.ssh /home/agent/.config/claude /home/agent/.claude",
      "cat > /home/agent/.screenrc <<'SCREENRC'\ndefscrollback 10000\nstartup_message off\ntermcapinfo xterm* ti@:te@\nhardstatus alwayslastline '%%{= bW} FxA Sandbox VM %%= scroll: Ctrl-a [  detach: Ctrl-a d '\nSCREENRC",
      "chown -R agent:agent /home/agent",
      "chmod 700 /home/agent/.ssh",
      # Lock the admin user's password (base image default creds)
      "passwd -l admin 2>/dev/null || true",
    ]
  }

  # The boot unit the controller waits for. Its /workspace link has no target here; the controller links the team's repo.
  provisioner "shell" {
    script            = "${path.root}/scripts/12-gce-startup.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }

  # Last: every tool a runner uses runs on this image's CPU, or the build fails.
  provisioner "shell" {
    script            = "${path.root}/scripts/14-tools-check.sh"
    environment_vars  = ["AGENT_IMAGE_KIND=core"]
    execute_command   = "sudo bash -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = false
  }
}
