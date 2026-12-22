#!/bin/bash
# 14-tools-check.sh: the build's last step: each tool a runner uses must run on this image's CPU,
# not only unpack (an x86_64 Nightly unpacks on the arm64 image, and never runs).
# A tool that does not run fails the build. Run as root.
set -uo pipefail
OPT="${OPT:-/opt}" PW="${PW:-/home/agent/.cache/ms-playwright}"
as_agent() { sudo -u agent "$@"; }
fail=0
runs() { local n="$1" out; shift
  if out="$("$@" 2>&1 < /dev/null)"; then echo "ok   $n: $(tail -1 <<< "$out")"; else echo "FAIL $n: $(tail -2 <<< "$out" | tr '\n' ' ')"; fail=1; fi; }
# A server with no safe --version: its ELF machine byte must be this CPU's.
elf=3e; [ "$(uname -m)" = aarch64 ] && elf=b7
cpu() { [ -e "$2" ] || return 0
  if [ "$(od -An -tx1 -j18 -N1 "$2" 2>/dev/null | tr -d ' ')" = "$elf" ]; then echo "ok   $1: built for $(uname -m)"
  else echo "FAIL $1: $2 is not built for $(uname -m)"; fail=1; fi; }

runs node node --version
runs claude claude --version
runs codex codex --version
# Firefox loads GTK for --version too, so this also proves its libraries are there.
[ "${AGENT_IMAGE_KIND:-fxa}" = core ] || runs "firefox nightly" as_agent "$OPT/firefox-nightly/firefox" --headless --version
# The FxA sign-in page never loads without Firestore. The journal gives the reason when it does not start.
[ "${AGENT_IMAGE_KIND:-fxa}" = core ] || runs firestore bash -c 'systemctl start firestore-emulator
  for _ in $(seq 30); do curl -fs -m 3 localhost:9090 && exit 0; sleep 2; done
  journalctl -u firestore-emulator -n 8 --no-pager -o cat; exit 1'
for b in "$PW"/firefox-*/firefox/firefox "$PW"/chromium-*/chrome-linux/chrome; do
  [ -x "$b" ] && runs "playwright ${b#"$PW"/}" as_agent "$b" --version
done
# The storage team's tools; one that did not install is skipped.
cpu spanner-emulator "$OPT/spanner-emulator/gateway_main"
cpu fake-gcs "$OPT/fake-gcs/fake-gcs-server"
# FxA's Sync server: its build only warns, so a missing one fails here.
[ "${AGENT_IMAGE_KIND:-fxa}" = core ] || [ -e "$OPT/syncserver/syncserver" ] || { echo "FAIL syncserver: $OPT/syncserver/syncserver is missing"; fail=1; }
cpu syncserver "$OPT/syncserver/syncserver"
[ "$fail" = 0 ] || echo "==> ERROR: a runner tool does not run on this image"
exit "$fail"
