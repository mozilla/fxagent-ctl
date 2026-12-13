#!/bin/bash
# Rust: the toolchain that the repo's rust-toolchain.toml pins, else stable, read-only for every user.
set -euo pipefail
RH=/opt/rust/rustup CH=/opt/rust/cargo
pk="build-essential pkg-config libssl-dev xz-utils"
dpkg -s $pk > /dev/null 2>&1 || { apt-get update -q || apt-get update -q || true; DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade $pk; } > /dev/null
want="$(sed -n 's/^channel *= *"\([0-9.]*\)".*/\1/p' "$SETUP_REPO/rust-toolchain.toml" 2>/dev/null | head -1)"
ru() { RUSTUP_HOME=$RH CARGO_HOME=$CH "$CH/bin/rustup" "$@"; }
[ -x "$CH/bin/rustup" ] || curl -sSf https://sh.rustup.rs | RUSTUP_HOME=$RH CARGO_HOME=$CH sh -s -- -y -q --no-modify-path --profile minimal --default-toolchain none > /dev/null
ru toolchain install "${want:-stable}" --profile minimal -c rustfmt -c clippy > /dev/null 2>&1
ru default "${want:-stable}" > /dev/null 2>&1
chmod -R a+rX /opt/rust
# Every agent shell finds the read-only toolchain, and keeps its own cargo registry.
grep -q '^# rust: toolchain' /etc/agent-env.sh 2>/dev/null || cat >> /etc/agent-env.sh <<ENV
# rust: toolchain (tools/rust.sh).
export RUSTUP_HOME=$RH CARGO_HOME=/home/agent/.cargo PATH=$CH/bin:\$PATH
ENV
RUSTUP_HOME=$RH "$CH/bin/rustc" --version
