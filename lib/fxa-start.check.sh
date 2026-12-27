#!/usr/bin/env bash
# Offline check for fxa-start --if-changed: a stack that already runs this tree is left alone, and anything else gets the full start.
#   bash lib/fxa-start.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")/.." && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
src="$here/packer/scripts/09-fxa-services.sh"
sed -n "/^cat > \/usr\/local\/bin\/fxa-start <<'FXASTART'$/,/^FXASTART$/p" "$src" | sed '1d;$d' > "$tmp/fxa-start"
check "fxa-start is valid bash" 0 "$(bash -n "$tmp/fxa-start"; echo $?)"
{ echo 'set -euo pipefail; log() { :; }; curl() { [ -z "${DOWN:-}" ]; }; pm2() { echo "$*" >> "$CALLS"; }'
  sed -n '/^STAMP=/,/^rm -f "\$STAMP"$/p' "$tmp/fxa-start" | sed "s#^STAMP=.*#STAMP='$tmp/stamp'#"; echo 'echo full'; } > "$tmp/gate"
command -v sha256sum >/dev/null || { mkdir "$tmp/bin"; printf '#!/bin/sh\nexec shasum -a 256\n' > "$tmp/bin/sha256sum"; chmod +x "$tmp/bin/sha256sum"; PATH="$tmp/bin:$PATH"; }
export CALLS="$tmp/calls" GIT_CONFIG_GLOBAL=/dev/null
r="$tmp/repo"; mkdir -p "$r/packages/123done" "$r/packages/fxa-auth-server/config"; cd "$r" || exit 1
git init -q . && printf 'secrets.json\n' > .gitignore && echo a > a && git add . && git -c user.name=t -c user.email=t@example.com commit -qm x
stamp() { bash -c "$(grep '^tree_id()' "$tmp/fxa-start"); tree_id" > "$tmp/stamp"; sleep 1; : > "$CALLS"; }
gate() { bash "$tmp/gate" "$@" | paste -sd, -; }
check "with no stamp: the full start" full "$(gate --if-changed)"
stamp; check "the same tree and a stack that answers: nothing to do" "|" "$(gate --if-changed)|$(cat "$CALLS")"
stamp; check "a plain fxa-start always starts" full "$(gate)"
stamp; check "a stack that does not answer: the full start" full "$(DOWN=1 gate --if-changed)"
stamp; echo b > a; check "a changed file: the full start" full "$(gate --if-changed)"
stamp; git -c user.name=t -c user.email=t@example.com commit -qam y; check "another commit: the full start" full "$(gate --if-changed)"
stamp; echo '{}' > packages/123done/secrets.json; check "123done's new secret restarts 123done alone" "|restart 123done" "$(gate --if-changed)|$(cat "$CALLS")"
stamp; echo '{}' > packages/fxa-auth-server/config/secrets.json; check "another new secret: the full start" full "$(gate --if-changed)"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
