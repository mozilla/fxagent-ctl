#!/bin/bash
# 08-playwright.sh: Playwright system dependencies for functional tests
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> Installing Playwright system dependencies..."

# System libraries only: browser binaries are installed from the workspace's pinned Playwright version, so the versions match.
npx playwright install-deps firefox chromium

# The verification skill trims recordings and extracts frames with ffmpeg; Playwright's own ffmpeg records only.
apt-get install -y --no-install-recommends ffmpeg
# The Nova font stack is "Segoe UI", "Ubuntu Sans", Roboto: without these a Nova screenshot renders in DejaVu Sans.
apt-get install -y --no-install-recommends fonts-ubuntu fonts-roboto

echo "==> Playwright system dependencies installed."
