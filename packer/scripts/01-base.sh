#!/bin/bash
# 01-base.sh: system packages for FxA development
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# The base image runs unattended-upgrades on boot, which races with these apt installs for the dpkg lock.
echo "==> Disabling unattended-upgrades..."
# The apt-daily timers respawn unattended-upgrade mid-build, so mask them too.
for unit in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer \
            apt-daily.service apt-daily-upgrade.service; do
  systemctl stop "$unit" 2>/dev/null || true
  systemctl disable "$unit" 2>/dev/null || true
  systemctl mask "$unit" 2>/dev/null || true
done
for _ in $(seq 1 60); do
  if ! pgrep -f 'apt-get|apt.systemd.daily|unattended-upgrade|dpkg' >/dev/null 2>&1; then
    break
  fi
  echo "  waiting for background apt/dpkg to finish..."
  sleep 2
done

echo "==> Updating package lists..."
apt-get update -qq

echo "==> Installing base packages..."
apt-get install -y -qq \
  build-essential \
  git \
  curl \
  wget \
  jq \
  dnsmasq-base \
  unzip \
  openssh-server \
  screen \
  htop \
  vim \
  ca-certificates \
  gnupg \
  lsb-release \
  python3 \
  python3-pip \
  python3-venv \
  pkg-config \
  libssl-dev \
  libgraphicsmagick1-dev \
  graphicsmagick

echo "==> Configuring SSH..."
systemctl enable ssh
sed -i 's/#PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin no/' /etc/ssh/sshd_config

echo "==> Creating 2GB swapfile..."
fallocate -l 2G /swapfile
chmod 600 /swapfile
mkswap /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
# Swap only under pressure.
echo 'vm.swappiness=10' >> /etc/sysctl.d/99-swap.conf

echo "==> Base packages installed."
