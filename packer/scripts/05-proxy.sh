#!/bin/bash
# 05-proxy.sh: the image has no proxy; remove any stale squid configuration.
set -euo pipefail

echo "==> Network: full internet access (VM is the sandbox boundary)"

rm -f /etc/squid/squid.conf /etc/squid/allowed_domains.txt 2>/dev/null || true

echo "==> Network configured (direct access, no proxy)"
