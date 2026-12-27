#!/bin/bash
# make-snapshot.sh <name>: snapshot the build guest with the FxA stack running. Run as root.
# No per-run secret is in the guest yet: the controller writes those after restore.
set -euo pipefail
name="${1:?snapshot name}"; fc=/usr/local/sbin/fc
g() { "$fc" ssh 0 "$@"; }
"$fc" boot
# agent-init appends to /etc/agent-env.sh at boot, so wait for it. A failed unit never turns active, so the wait has a limit.
w0="$(date +%s)"; until [ "$(g 'systemctl is-active agent-init fxa-gce-checkout' 2>/dev/null | grep -cx active)" = 2 ]; do [ $(( $(date +%s) - w0 )) -lt 300 ] || { echo "ERROR: agent-init not done after 300s: $(g 'systemctl is-active agent-init fxa-gce-checkout' 2>&1 | tr '\n' ' ')" >&2; exit 1; }; sleep 2; done
t0="$(date +%s)"
g 'sudo -u agent bash -c "cd /workspace && nohup setsid bash -c \"source /etc/agent-env.sh && fxa-start\" > /tmp/fxa-start.log 2>&1 < /dev/null &"'
until g 'curl -sf -o /dev/null http://127.0.0.1:3030/ && curl -sf -o /dev/null http://127.0.0.1:9000/__heartbeat__' 2>/dev/null; do
  [ $(( $(date +%s) - t0 )) -lt 900 ] || { echo "ERROR: stack not up after 900s" >&2; g 'tail -30 /tmp/fxa-start.log' >&2; exit 1; }
  sleep 3
done
echo "stack answered after $(( $(date +%s) - t0 ))s"
# Start Claude once, so its 300 MB binary is in the frozen memory: the first start in a slot otherwise reads it from disk (1 to 5 s).
# A throwaway home and a dead address: no session, id or key of this start stays in the snapshot.
g 'sudo -u agent bash -c "source /etc/agent-env.sh; h=\$(mktemp -d); cd /tmp && HOME=\$h ANTHROPIC_BASE_URL=http://127.0.0.1:9 ANTHROPIC_API_KEY=none timeout 15 claude -p hi >/dev/null 2>&1 < /dev/null; rm -rf \$h"' || true
# Let the late starters settle before the memory is frozen.
sleep 30
g 'free -m | sed -n 2p'
"$fc" snapshot "$name"
