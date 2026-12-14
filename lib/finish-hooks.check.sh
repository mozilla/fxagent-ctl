#!/usr/bin/env bash
# Offline check of the finish hooks seam (lib/finish.sh _finish_repo_hooks, _finish_hook, finish_ci_gate): the core
# holds no FxA knowledge, mozilla/fxa and its copies get the hooks of repos/mozilla__fxa/finish.sh, and another repo
# gets none. The FxA functions are stubs here that write a marker; their own checks test what they do.
#   bash lib/finish-hooks.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd -P)"
tmp="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$tmp"' EXIT
core="$here/finish.sh" fxa="$here/../repos/mozilla__fxa/finish.sh"

for s in fxa-settings check-frozen db-migrations Functional _finish_risk_section _finish_media_note _finish_check_frozen \
    _finish_check_migrations finish_approve_functional_gate; do
  check "lib/finish.sh does not name $s" 0 "$(grep -c -- "$s" "$core")"
done
check "the ship path calls each hook" "1|1|1|3" "$(grep -c '_finish_hook checks "\$worktree"' "$core")|$(grep -c '_finish_hook pr_body "\$worktree"' "$core")|$(grep -c '_finish_hook pr_note "\$worktree"' "$core")|$(grep -c '^ *finish_ci_gate "\$pr_url"$' "$core")"
check "the pass approves a stuck gate through the hook" 1 "$(grep -c 'finish_ci_gate "\$url"' "$here/../fxa-sandbox-ctl")"

eval "$(sed -n '/^_finish_repo_hooks() {/,/^}/p;/^_finish_hook() {/,/^}/p;/^finish_ci_gate() {/,/^}/p' "$core")"
# The real file, with each FxA function replaced by a marker.
export SANDBOX_ROOT="$tmp/root" M="$tmp/ran"
mkdir -p "$SANDBOX_ROOT/repos/mozilla__fxa" "$tmp/plain" "$tmp/copy/packages/fxa-settings" "$tmp/db/packages/db-migrations/databases"
{ cat "$fxa"
  for f in _finish_risk_section _finish_media_note _finish_check_migrations finish_approve_functional_gate; do
    printf '%s() { echo "%s $*" >> "$M"; }\n' "$f" "$f"; done
  printf '_finish_check_frozen() { echo "_finish_check_frozen $*" >> "$M"; [ -z "${REFUSE:-}" ]; }\n'
} > "$SANDBOX_ROOT/repos/mozilla__fxa/finish.sh"

# all <slug> <worktree>   Every hook once, as the ship path calls them. Prints the markers, sorted.
all() {
  rm -f "$M"; PIPE_REPO_SLUG="$1"
  _finish_hook checks "$2"; _finish_hook pr_body "$2" body notes >/dev/null; _finish_hook pr_note "$2" base 0 >/dev/null
  finish_ci_gate "https://github.com/$1/pull/7"
  sort "$M" 2>/dev/null | paste -sd'|' -
}
exp() { printf '_finish_check_frozen %s|_finish_check_migrations %s|_finish_media_note %s base 0|_finish_risk_section %s body notes|finish_approve_functional_gate https://github.com/%s/pull/7' "$2" "$2" "$2" "$2" "$1"; }

check "mozilla/fxa runs each hook, with the caller's arguments" "$(exp mozilla/fxa "$tmp/plain")" "$(all mozilla/fxa "$tmp/plain")"
check "a repo with no file runs none, right after an FxA run" "" "$(all example/app "$tmp/plain")"
check "a repo with no file: no output, exit 0" "|0|0" "$(PIPE_REPO_SLUG=example/app; _finish_hook pr_body "$tmp/plain" body notes; printf '|%s' "$?"; _finish_hook checks "$tmp/plain"; printf '|%s' "$?")"
check "the slug matches in any case" "$(exp Mozilla/FxA "$tmp/plain")" "$(all Mozilla/FxA "$tmp/plain")"
check "no slug and no FxA path: none" "" "$(all "" "$tmp/plain")"
# A copy of FxA under another slug: the path gates reach it, the gate only when the operator lists it.
check "a copy by its settings folder gets the worktree hooks, and no gate" "$(exp example/copy "$tmp/copy" | sed 's/|finish_approve.*//')" "$(all example/copy "$tmp/copy")"
check "a copy by its migrations folder gets them too" "$(exp example/copy "$tmp/db" | sed 's/|finish_approve.*//')" "$(all example/copy "$tmp/db")"
g() { git -c init.defaultBranch=main -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@example.com "$@"; }
g init -q "$tmp/fz"; mkdir "$tmp/fz/_scripts"; echo x > "$tmp/fz/_scripts/check-frozen.ts"
g -C "$tmp/fz" add . && g -C "$tmp/fz" commit -qm one && g -C "$tmp/fz" update-ref refs/remotes/origin/main HEAD
check "a copy by the frozen list on origin gets them too" "$(exp example/copy "$tmp/fz" | sed 's/|finish_approve.*//')" "$(all example/copy "$tmp/fz")"
check "a repo in FXA_GATE_REPOS gets the gate hook" "finish_approve_functional_gate https://github.com/example/app/pull/7" "$(FXA_GATE_REPOS="mozilla/fxa example/app" all example/app "$tmp/plain" | tr '|' '\n' | grep gate)"

# The gate itself: off by default, it never reads the token or calls CircleCI; with FXA_GATE_APPROVE=1 it goes on.
gate() { ( eval "$(sed -n '/^finish_approve_functional_gate() {/,/^}/p' "$fxa")"; circleci_token() { echo asked >> "$tmp/tok"; }; curl() { echo called >> "$tmp/tok"; }
  rm -f "$tmp/tok"; finish_approve_functional_gate https://github.com/mozilla/fxa/pull/7 2>&1 | grep -c 'waits for a maintainer'; [ -e "$tmp/tok" ] && echo token || echo none ) | paste -sd'|' -; }
check "the gate waits for a maintainer by default, with no token read" "1|none" "$(unset FXA_GATE_APPROVE; gate)"
check "FXA_GATE_APPROVE=1 lets the host go on" "0|token" "$(FXA_GATE_APPROVE=1 gate)"

# The refusal names its check, for the fix run's end code.
PIPE_REPO_SLUG=mozilla/fxa; _FINISH_CHECK_WHY=repo
REFUSE=1 _finish_hook checks "$tmp/plain"; check "a frozen refusal fails the hook and names itself" "1|frozen" "$?|$_FINISH_CHECK_WHY"
_finish_check_migrations() { return 1; }
_finish_hook checks "$tmp/plain"; check "a migration refusal does too" "1|migration" "$?|$_FINISH_CHECK_WHY"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
