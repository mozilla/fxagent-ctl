#!/usr/bin/env bash
# Offline check for the shared runner list: processes on one host share one gcloud list for a while,
# a create or delete drops it, and a failed list is never read as "no runners".
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
LOG_DIR="$tmp/logs" VM_PREFIX=agent FXA_GCE_ZONES="z-a z-b"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
pat='/^_lock_take_stale() {/,/^}/p'; eval "$(sed -n "$pat" "$here/config.sh")"
for f in _gce_zones_csv _gce_list_file _gce_list_fresh _gce_list_all _gce_list_forget _gce_list_running vm_is_running vm_list; do
  pat="/^${f}() {/,/^}/p"; eval "$(sed -n "$pat" "$here/vm-gce.sh")"; done
_GCE_LIST_TTL=20; _GCE_RUNNING=""; _GCE_RUNNING_AT=0
vm_name() { echo "agent-$1"; }; _epoch_of() { echo 0; }; sleep() { :; }
printf 'agent-a\tRUNNING\t2026-01-01\nagent-b\tTERMINATED\t2026-01-01\n' > "$tmp/gce"
_gce() { echo x >> "$tmp/calls"; [ ! -f "$tmp/down" ] || return 1; [ ! -f "$tmp/race" ] || echo "$RANDOM" > "${LOG_DIR}/gce-list-agent.tsv.gen"; cat "$tmp/gce"; }
calls() { wc -l < "$tmp/calls" 2>/dev/null | tr -d ' ' || echo 0; }
mkdir -p "$LOG_DIR"
# Each call is its own process, as each run and dashboard feed is.
r1="$( (vm_is_running a && echo up) )"; r2="$( (vm_is_running b || echo down) )"; n="$(vm_list | cut -f1 | paste -sd, -)"
check "three processes: one gcloud list; a runs, b does not; vm_list names both" "1|up|down|agent-a,agent-b" "$(calls)|$r1|$r2|$n"
( _gce_list_forget ); vm_list > /dev/null
check "after a create or delete, the next list asks GCE" "2" "$(calls)"
( _gce_list_forget ); touch "$tmp/down"; out="$(_gce_list_all)"; rc=$?
check "a failed list fails, and leaves no shared file" "1||0" "$rc|$out|$(ls "$LOG_DIR" | grep -c 'tsv$')"
r="$( (vm_is_running zz && echo up) 2>/dev/null )"
check "a failed list: vm_is_running answers running, not stopped" "up" "$r"
rm -f "$tmp/down"; touch "$tmp/race"; out="$(_gce_list_all | wc -l | tr -d ' ')"
check "a create during the list: the caller gets it, the host does not share it" "2|0" "$out|$(ls "$LOG_DIR" | grep -c 'tsv$')"
rm -f "$tmp/race"; mkdir "$LOG_DIR/gce-list-agent.tsv.lock"; before="$(calls)"; out="$(_gce_list_all | wc -l | tr -d ' ')"
check "a lock held by another lister: wait, then list alone" "2|$((before + 1))" "$out|$(calls)"
[ "$fail" = 0 ] && echo "all checks pass"
