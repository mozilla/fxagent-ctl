#!/usr/bin/env bash
# Offline check for verify.sh's payments-next row: agent-env's NODE_ENV=development breaks its Babel transform, so the row sets test.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
add() { dir="$2" cmd="$3"; }; pre="" r="app/\[locale\]/page.tsx" p=apps/payments/next
row="$(grep -A2 '^    apps/payments/next)' "$(dirname "$0")/verify.sh" | grep -m1 'add ')"
eval "${row% ;;}"
check "payments-next runs jest under NODE_ENV=test on the related tests, in the app" \
  "apps/payments/next|NODE_ENV=test npx jest -c jest.config.ts --findRelatedTests app/\[locale\]/page.tsx" "$dir|$cmd"
exit "$fail"
