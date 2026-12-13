#!/usr/bin/env bash
# verify.sh [--quick|--live]   The team's own verify commands, then its services, its app and the health URL. See SKILL.md.
set -uo pipefail
D=/etc/fxa-team-setup W="$(readlink -f /workspace)" LOG=/home/agent/.team-app.log
rows=() rc=0
row() { rows+=("$(printf '%-5s %s' "$1" "$2")"); [ "$1" = PASS ] || rc=1; }
[ -f /run/fxa-profile/ready ] || { echo "FAIL: the sandbox is not ready: $(cat /run/fxa-profile/failed 2>/dev/null || echo 'see /var/log/profile-boot.log')"; exit 1; }
cd "$W" || exit 2
source /etc/agent-env.sh
# step <file> <seconds>   Run one of the team's commands, with a row and a log.
step() {
  [ -f "$D/$1" ] || return 0
  local log="/tmp/team-verify-$1.log"
  echo "== $1: $(cat "$D/$1")"
  if timeout "$2" bash "$D/$1" > "$log" 2>&1 < /dev/null; then row PASS "$1: $(cat "$D/$1")"
  else tail -30 "$log"; row FAIL "$1: $(cat "$D/$1") (log: $log)"; fi
}
if [ "${1:-}" != --live ]; then
  step quality 1800; step unit 1800
  [ "${1:-}" = --quick ] || step integration 3000
fi
if [ "${1:-}" != --quick ]; then
  step up 900
  if [ -f "$D/run" ]; then
    echo "== run: $(cat "$D/run")"
    # setsid: the app outlives this script, so the agent can call it.
    nohup setsid bash "$D/run" > "$LOG" 2>&1 < /dev/null &
    if [ -f "$D/health" ]; then
      for _ in $(seq 120); do [ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$(cat "$D/health")")" = 200 ] && break; sleep 2; done
      [ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$(cat "$D/health")")" = 200 ] && row PASS "the app answers 200 on $(cat "$D/health")" \
        || { tail -30 "$LOG"; row FAIL "the app did not answer 200 on $(cat "$D/health") (log: $LOG)"; }
    fi
  fi
fi
[ "${#rows[@]}" -gt 0 ] || row FAIL "the team set no verify command (setup.verify in the team record)"
{ echo "team-verify $(date -u +%FT%TZ) ${1:-default}"; printf '%s\n' "${rows[@]}"; } > "$W/.fxa-verify-verdict.txt"
echo; echo "== verdict"; sed 1d "$W/.fxa-verify-verdict.txt"
exit "$rc"
