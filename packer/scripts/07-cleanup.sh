#!/bin/bash
# 07-cleanup.sh: trim the golden image
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

echo "==> Cleaning up to reduce image size..."

apt-get autoremove -y -qq
apt-get clean
rm -rf /var/lib/apt/lists/*

npm cache clean --force 2>/dev/null || true

# Go build artifacts, when Go was installed for goaws.
rm -rf /tmp/gopath
rm -rf /root/go

rm -rf /tmp/*
rm -rf /var/tmp/*

find /var/log -type f -name "*.log" -exec truncate -s 0 {} \;
journalctl --vacuum-time=1s 2>/dev/null || true

echo "==> Cleanup complete."
echo "==> Golden image is ready."
