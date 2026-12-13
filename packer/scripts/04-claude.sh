#!/bin/bash
# 04-claude.sh: Bun for Claude Code's plugins (03b-toolchain.sh installs Claude Code)
set -euo pipefail

# Several Claude Code plugins (such as claude-mem) ship hooks that call `bun`; without it each tool call logs a hook error.
echo "==> Installing Bun..."
# Install to /opt/bun, not root's $HOME/.bun, and link into /usr/local/bin so every user has it on PATH.
export BUN_INSTALL=/opt/bun
mkdir -p "$BUN_INSTALL"
curl -fsSL https://bun.sh/install | bash
# If the installer ignored BUN_INSTALL, copy from $HOME/.bun.
if [ ! -x "${BUN_INSTALL}/bin/bun" ] && [ -x "${HOME}/.bun/bin/bun" ]; then
  cp -r "${HOME}/.bun/." "${BUN_INSTALL}/"
fi
ln -sf "${BUN_INSTALL}/bin/bun" /usr/local/bin/bun
ln -sf "${BUN_INSTALL}/bin/bunx" /usr/local/bin/bunx 2>/dev/null || true
chmod -R a+rX "$BUN_INSTALL"

echo "==> Bun version: $(bun --version 2>/dev/null || echo 'install failed')"

echo "==> Bun installed."
