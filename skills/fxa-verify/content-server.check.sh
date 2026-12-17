#!/usr/bin/env bash
# Offline check for verify.sh's content-server row: mocha runs the server tests beside the changed code.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
t="$(mktemp -d "${TMPDIR:-/tmp}/cs.XXXXXX")"; trap 'rm -rf "$t"' EXIT
p=packages/fxa-content-server; mkdir -p "$t/$p/server/lib" "$t/$p/app/scripts"
touch "$t/$p/server/lib/404.js" "$t/$p/server/lib/404.test.js" "$t/$p/server/lib/a.js" "$t/$p/server/lib/b.test.js" "$t/$p/app/scripts/x.js"
row="$(sed -n '/^    packages\/fxa-content-server)/,/;;$/p' "$(dirname "$0")/verify.sh" | sed '1d; $s/;;$//')"
run() { ( cd "$t"; pre=""; add() { printf '%s|%s' "$2" "$3"; }; code=("$@"); eval "$row" ); }
check "a changed server file runs its beside test, once" \
  "$p|NODE_ENV=test npx mocha --reporter spec server/lib/404.test.js " "$(run "$p/server/lib/404.js" "$p/server/lib/404.test.js")"
check "a changed test file runs itself" "$p|NODE_ENV=test npx mocha --reporter spec server/lib/b.test.js " "$(run "$p/server/lib/b.test.js")"
check "no beside test: the row says so and runs nothing" "." "$(run "$p/server/lib/a.js" "$p/app/scripts/x.js" | cut -d'|' -f1)"
exit "$fail"
