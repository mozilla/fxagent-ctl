#!/usr/bin/env bash
# Offline check for developer sandboxes (devbox.sh): limits, the owner's rule, the boot's order, and the idle stop.
#   bash lib/devbox.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
export FXA_SESSION_DIR="$tmp/s" LOG_DIR="$tmp/logs" FXA_VM_BACKEND=gce FXA_GCE_PROJECT=p PIPE_PROFILE=fxa PIPE_REPO_SLUG=o/r; mkdir -p "$tmp/s" "$tmp/logs"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }; _lock_take_stale() { :; }; _retry() { "$@"; }
source "$here/session.sh"; source "$here/devbox.sh"
pat='/^_session_key() {/,/^}/p'; eval "$(sed -n "$pat" "$here/../fxa-sandbox-ctl")"
sessions_paused() { return 1; }; nohup() { echo "$*" >> "$tmp/boots"; }
worktree_branch_for() { echo "$1"; }; vm_name() { echo "vm-$1"; }
pipeline_ensure_clone() { :; }; worktree_repo_root() { echo "$tmp"; }; git() { [ "$3" = fetch ] || echo "0123456789012345678901234567890123456789"; }
worktree_copy_secrets() { :; }; _gce_zone() { echo 10.42.0.9; }; agent_prewarm_stack() { echo prewarm >> "$tmp/calls"; }
agent_run() { echo "run dev=$FXA_DEVBOX max=$FXA_GCE_MAX_RUN_SECONDS pin=$FXA_PIN_SHA" >> "$tmp/calls"; return "${RUN_RC:-0}"; }
agent_stop() { echo "stop $1" >> "$tmp/calls"; }; _session_save() { echo save >> "$tmp/calls"; }
vm_exec() { case "$*" in *loadavg*) echo "$USE" ;; *) echo "exec $*" >> "$tmp/calls" ;; esac; }
gcloud() { case "$*" in *" cp "*) cp "$4" "$tmp/gw.json" ;; *" rm "*) rm -f "$tmp/gw.json" ;; esac; }
ssh-keygen -q -t ed25519 -N '' -C 'a b' -f "$tmp/k"
up() { cmd_devbox up --owner "$1" --key-file "${2:-$tmp/k.pub}" 2>&1; }

for bad in 'ssh-rsa AAAA' "ssh-ed25519 AAAA'; id; '" 'command="x" ssh-ed25519 A'; do printf '%s\n' "$bad" > "$tmp/bad"; check "refused as a key: ${bad:0:14}" "ERROR: --key-file must hold an ed25519 public key" "$(up dev@example.com "$tmp/bad")"; done
key="$(up Dev@Example.com)"
check "up makes a record that is no Slack session, and boots in the background" "starting|dev|dev@example.com|0|1|1" \
  "$(session_get "$key" state)|$(session_get "$key" source)|$(session_get "$key" owner)|$(_session_live_count)|$(_session_live_count dev)|$(grep -c "devbox-boot $key" "$tmp/boots")"
check "one a person" "ERROR: you already have a sandbox: stop it first (fxagent down)" "$(up dev@example.com)"
k2="$(up two@example.com)"
check "two a team" "ERROR: the team fxa already has 2 sandboxes" "$(up three@example.com)"
check "the lock is free after each refusal" "no" "$([ -d "$tmp/s/.task-cap.lock" ] && echo yes || echo no)"
check "another person's sandbox is not there for me" "ERROR: you have no sandbox ${k2}|starting" "$(cmd_devbox down "$k2" --owner dev@example.com 2>&1)|$(session_get "$k2" state)"

cmd_devbox_boot "$key" >/dev/null 2>&1
check "the boot: the runner, then the person's key, then the stack" "run dev=1 max=14400 pin=0123456789012345678901234567890123456789|key|prewarm" \
  "$(sed "s/^exec.*restrict,pty,port-forwarding ssh-ed25519.*/key/" "$tmp/calls" | grep -E '^(run|key|prewarm)' | paste -sd'|' -)"
check "the gateway's record names the owner and has ssh" "dev@example.com|10.42.0.9|true|true" "$(jq -r '"\(.owner_email)|\(.ip)|\(.ssh)|\(.expires > now + 14000)"' "$tmp/gw.json")"
check "list shows only my own, active" "$key active" "$(cmd_devbox list --owner dev@example.com | jq -r '.[] | "\(.name) \(.state)"')"
RUN_RC=1 cmd_devbox_boot "$k2" >/dev/null 2>&1
check "a failed boot says why" "failed|the sandbox did not start" "$(session_get "$k2" state)|$(session_get "$k2" why)"

ago() { jq --argjson s "$1" '.last_activity = now - $s' "$tmp/s/$key.json" > "$tmp/x" && mv "$tmp/x" "$tmp/s/$key.json"; }
USE=busy; ago 4000; devbox_sweep "$key"; check "in use: it stays, and its clock starts again" "active|yes" "$(session_get "$key" state)|$(jq -r 'if .last_activity > now - 60 then "yes" else "no" end' "$tmp/s/$key.json")"
USE=""; ago 4000; devbox_sweep "$key"; check "no answer is not idle" active "$(session_get "$key" state)"
USE=idle; ago 1000; devbox_sweep "$key"; check "idle for less than the limit: it stays" active "$(session_get "$key" state)"
: > "$tmp/calls"; ago 2000; check "idle past the limit: the sweep stops it" "stopped ${key}" "$(session_idle_sweep 2>/dev/null)"
sleep 0.3
check "the stop saves the work, then deletes the runner and the gateway's record" "stopped|idle|save|stop ${key}|gone" "$(session_get "$key" state)|$(session_get "$key" why)|$(paste -sd'|' "$tmp/calls")|$([ -f "$tmp/gw.json" ] && echo there || echo gone)"
k3="$(up dev@example.com)"; check "after a stop, a new one starts" "starting" "$(session_get "$k3" state)"
cmd_devbox down "$k3" --owner dev@example.com >/dev/null 2>&1; check "down stops one that still boots" "stopped" "$(session_get "$k3" state)"
check "and its boot does not start a runner after that" "0" "$(: > "$tmp/calls"; cmd_devbox_boot "$k3" >/dev/null 2>&1; grep -c '^run' "$tmp/calls")"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
