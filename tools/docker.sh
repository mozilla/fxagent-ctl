#!/bin/bash
# Docker, rootless only: the daemon and the containers run as agent, so the egress firewall (by user)
# covers them, and the Docker socket is not root.
set -euo pipefail
U="$(id -u agent)"
ok() { sudo -u agent -H bash -c "source /etc/agent-env.sh && docker info" > /dev/null 2>&1 < /dev/null; }
if ! ok; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
  apt-get update -q > /dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin \
    docker-ce-rootless-extras uidmap slirp4netns dbus-user-session > /dev/null
  # No root daemon: its socket would be root for whoever reaches it, and its traffic skips the firewall.
  systemctl disable --now docker.service docker.socket > /dev/null 2>&1 || true
  grep -q '^agent:' /etc/subuid || usermod --add-subuids 100000-165535 --add-subgids 100000-165535 agent
  # Ubuntu 24.04 refuses an unprivileged user namespace unless a profile allows the binary.
  if [ -d /etc/apparmor.d ] && [ ! -f /etc/apparmor.d/usr.bin.rootlesskit ]; then
    cat > /etc/apparmor.d/usr.bin.rootlesskit <<'AA'
abi <abi/4.0>,
include <tunables/global>
/usr/bin/rootlesskit flags=(unconfined) {
  userns,
  include if exists <local/usr.bin.rootlesskit>
}
AA
    systemctl restart apparmor 2>/dev/null || true
  fi
  # The agent's systemd runs with no login, so its Docker daemon starts at boot.
  loginctl enable-linger agent
  systemctl start "user@$U.service"
  grep -q 'rootless Docker' /etc/agent-env.sh || cat >> /etc/agent-env.sh <<'ENV'
# docker: rootless Docker (tools/docker.sh).
export XDG_RUNTIME_DIR=/run/user/$(id -u) DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock
ENV
  sudo -u agent -H bash -c "source /etc/agent-env.sh && dockerd-rootless-setuptool.sh install" < /dev/null > /dev/null
  for _ in $(seq 30); do ok && break; sleep 2; done
fi
sudo -u agent -H bash -c "source /etc/agent-env.sh && docker info --format 'docker {{.ServerVersion}}'" < /dev/null
