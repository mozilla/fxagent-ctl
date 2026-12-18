#!/usr/bin/env bash
# Offline check: a wrap-up ends when its session is stopped, and a cited line 0 does not fail the feedback bundle.
set -euo pipefail
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
ctl="$(dirname "$0")/../fxa-sandbox-ctl"
eval "$(sed -n '/^_session_finish_stopped() {/,/^}/p' "$ctl")"
st=""; session_get() { echo "$st"; }
for s in wrapping:no stopped:yes paused:yes active:no; do
  st="${s%%:*}"; got=no; _session_finish_stopped agent-x 2>/dev/null && got=yes
  check "state ${st}: the wrap-up wait ends" "${s##*:}" "$got"
done
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
git -C "$tmp" init -q && printf 'a\nb\nc\n' > "$tmp/x.ts" && git -C "$tmp" add x.ts && git -C "$tmp" -c user.email=t@example.com -c user.name=t commit -qm x
repo="$tmp"
eval "$(sed -n '/^  _show_ref() {/,/^  }/p' "$ctl")"
check "a cited line 0 shows the first lines" "1|2" "$(_show_ref HEAD x.ts 0 2 | grep -cE '^ +1 \| a$')|$(_show_ref HEAD x.ts 0 2 | grep -c ' | ')"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
