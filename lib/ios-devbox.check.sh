#!/usr/bin/env bash
# Offline check of ios-devbox with a fake nsc, ssh and helper: up makes one Mac, down destroys it, and a Mac
# that Namespace still lists is an error.
#   bash lib/ios-devbox.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
LOG_DIR="$tmp/logs"; SANDBOX_ROOT="$tmp/root"; FXA_DEVBOX_POLL=0
mkdir -p "$LOG_DIR" "$SANDBOX_ROOT/templates/ios" "$SANDBOX_ROOT/profiles/fxa-ios"
echo BOOT > "$SANDBOX_ROOT/profiles/fxa-ios/mac-boot.sh"; echo EGRESS > "$SANDBOX_ROOT/profiles/fxa-ios/mac-egress.sh"
calls="$tmp/calls"; : > "$calls"; : > "$tmp/live"
printf '#!/bin/bash\necho "helper $* conf=$(grep -c ^IOS_ "$FXA_IOS_CONF")" >> "%s"\n' "$calls" > "$SANDBOX_ROOT/templates/ios/ios"
chmod +x "$SANDBOX_ROOT/templates/ios/ios"
_retry() { "$@"; }
nsc() {
  echo "nsc $*" >> "$calls"
  case "$1" in
    auth) [ ! -f "$tmp/loggedout" ] ;;
    create) local f="" a=""; for a in "$@"; do
        [ "$f" = 1 ] && { echo '{"cluster_id":"macid1","ssh_proxy_endpoint":"wss://gate.r1.nscluster.cloud/macid1/22","password":"SECRETPW"}' > "$a"; f=""; }
        [ "$a" = --output_json_to ] && f=1; done; echo macid1 > "$tmp/live" ;;
    destroy) [ -f "$tmp/stuck" ] && return 1; : > "$tmp/live" ;;
    list) [ -s "$tmp/live" ] || { echo null; return 0; }; jq -Rn '[inputs | {cluster_id: .}]' < "$tmp/live" ;;
  esac
}
ssh() {
  case "$*" in *" true") return 0 ;; esac
  local in=""; in="$(cat)"; echo "ssh $in" >> "$calls"
  [ "$in" = BOOT ] && { [ -f "$tmp/noboot" ] && { echo "FAILED: no Xcode"; return 1; }
    printf 'IOS_MAC_USER=runner\nIOS_DEVELOPER_DIR=/A/D\nIOS_UDID=U-1\nIOS_REMOTE_ROOT=/Users/runner/firefox-ios\nIOS_INNER_PORT=2222\n'; }
  return 0
}
# shellcheck source=/dev/null
source "$here/ios.sh"; source "$here/ios-devbox.sh"
n="$(_devbox_name)"
n_calls() { grep -c -- "$1" "$calls"; }

check "more than 180 minutes is refused" 1 "$(cmd_ios_devbox up --minutes 181 >/dev/null 2>&1; echo $?)"
check "a missing number is refused" 1 "$(cmd_ios_devbox up --minutes >/dev/null 2>&1; echo $?)"
touch "$tmp/loggedout"
check "no nsc login: no Mac" "1 0" "$(cmd_ios_devbox up >/dev/null 2>&1; echo "$? $(n_calls 'nsc create')")"
rm "$tmp/loggedout"; touch "$tmp/noboot"
check "a failed boot destroys the Mac" "1 1 0" "$(cmd_ios_devbox up >/dev/null 2>&1; echo "$? $(n_calls 'nsc destroy macid1') $(wc -c < "$tmp/live" | tr -d ' ')")"
rm "$tmp/noboot"; : > "$calls"
out="$(cmd_ios_devbox up --minutes 30 --stack 2>&1)"
check "up labels the Mac and sets its time" 1 "$(n_calls "--duration 30m .*--label fxa-run=$n ")"
check "up prints the ssh and VNC commands" 2 "$(grep -cE 'nsc (ssh|vnc) macid1' <<< "$out")"
check "no VNC password in the output or the files" 0 "$( { echo "$out"; cat "$LOG_DIR"/*; } | grep -c SECRETPW)"
check "no egress allowlist by default" 0 "$(n_calls 'ssh EGRESS')"
check "--stack opens the tunnel with the Mac's settings" 1 "$(n_calls 'helper up conf=8')"
cmd_ios_devbox up >/dev/null
check "a second up reuses the Mac" 1 "$(n_calls 'nsc create')"
check "status shows it" 1 "$(cmd_ios_devbox status | grep -c 'Mac macid1')"
touch "$tmp/stuck"
check "down fails while Namespace lists the Mac" 1 "$(cmd_ios_devbox down >/dev/null 2>&1; echo $?)"
rm "$tmp/stuck"
check "down confirms the Mac is gone" "The dev box macid1 is gone." "$(cmd_ios_devbox down 2>/dev/null)"
check "down keeps no key" 0 "$(ls "$LOG_DIR" | grep -c .)"
cmd_ios_devbox up --egress >/dev/null
check "--egress loads the allowlist" 1 "$(n_calls 'ssh EGRESS')"
: > "$tmp/live"
check "status forgets a Mac whose time ended" "The dev box is gone: its time ended." "$(cmd_ios_devbox status)"
exit "$fail"
