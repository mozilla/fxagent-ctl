#!/usr/bin/env bash
# Offline check for the FxA iOS team: runner.ios is validated, a record with it loads as an iOS run,
# a team loaded after it is not one, and only an iOS run gets the ios-verify skill.
#   bash lib/ios-team.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"

errs() { local f=""; f="$(mktemp -d)/ios.json"; printf '%s' "$1" > "$f"; python3 "$here/team_record.py" validate "$f" 2>&1 | grep -c "$2" || true; rm -rf "$(dirname "$f")"; }
ios='{ "schema": 1, "name": "ios", "repos": [ { "slug": "mozilla-mobile/firefox-ios", "role": "work" }, { "slug": "mozilla/fxa", "role": "dep" } ], "stack": { "kind": "fxa" }, "runner": { "ios": true } }'
check "runner.ios is a flag" 1 "$(errs '{ "schema": 1, "name": "ios", "repos": [ { "slug": "mozilla/fxa", "role": "work" } ], "stack": { "kind": "fxa" }, "runner": { "ios": "yes" } }' 'runner.ios must be true or false')"
check "runner.ios and runner.android are not both on" 1 "$(errs '{ "schema": 1, "name": "ios", "repos": [ { "slug": "mozilla/fxa", "role": "work" } ], "stack": { "kind": "fxa" }, "runner": { "ios": true, "android": true } }' 'cannot both be on')"
check "runner.ios needs the FxA stack" 1 "$(errs '{ "schema": 1, "name": "ios", "repos": [ { "slug": "mozilla-mobile/firefox-ios", "role": "work" } ], "stack": { "kind": "none" }, "prompts": { "goal_md": "g" }, "runner": { "ios": true } }' 'runner.ios needs stack.kind fxa')"
check "an iOS record with the FxA stack is valid" 0 "$(errs "$ios" 'runner.ios')"

# Each load in its own shell: one process holds one profile.
load() { (cd "$here/.." && HOME="$lt" FXA_TEAMS_DIR="$lt" bash -c 'source lib/config.sh >/dev/null 2>&1; source lib/pipeline.sh
  for t in "$@"; do pipeline_load "$t" >/dev/null 2>&1 || exit 1; done
  printf "%s|%s|%s" "${PIPE_IOS:-}" "${FXA_IOS:-}" "${FXA_ANDROID:-}"' _ "$@"); }
lt="$(mktemp -d)"
printf '%s' "$ios" > "$lt/ios.json"
printf '{ "schema": 1, "name": "plain", "repos": [ { "slug": "example/plain", "role": "work" } ], "stack": { "kind": "none" }, "prompts": { "goal_md": "g" } }' > "$lt/plain.json"
check "an iOS team loads as an iOS run" "1|1|" "$(load ios)"
check "a team loaded after an iOS team is not one" "||" "$(load ios plain)"
rm -rf "$lt"

# The pattern goes through a variable: bash 3.2 brace-expands it inside "$(...)".
pat='/^_vm_skill_allowlist() {/,/^}/p'; eval "$(sed -n "$pat" "$here/agent.sh")"
_vm_repo_dirs() { :; }
check "an iOS run gets ios-verify" 1 "$(FXA_IOS=1 _vm_skill_allowlist | grep -cx ios-verify)"
check "another run does not" 0 "$(_vm_skill_allowlist | grep -cx ios-verify)"
exit "$fail"
