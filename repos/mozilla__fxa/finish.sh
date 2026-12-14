#!/usr/bin/env bash
# The finish hooks (repo_finish_*) of mozilla/fxa and its copies; lib/finish.sh sources this file and calls them.

# repo_finish_claims <slug> [worktree]   A repo in FXA_GATE_REPOS, or a copy of FxA by the paths the checks read.
repo_finish_claims() {
  [ -z "$1" ] || case " ${FXA_GATE_REPOS:-} " in *" $1 "*) return 0 ;; esac
  [ -n "${2:-}" ] || return 1
  [ -d "$2/packages/fxa-settings" ] || [ -d "$2/packages/db-migrations/databases" ] \
    || git -C "$2" cat-file -e "origin/${FXA_WORKTREE_BASE:-main}:_scripts/check-frozen.ts" 2>/dev/null
}

# repo_finish_checks <worktree>   The checks before the commit. _FINISH_CHECK_WHY names the one that refused.
repo_finish_checks() {
  _FINISH_CHECK_WHY=frozen; _finish_check_frozen "$1" || return 1
  _FINISH_CHECK_WHY=migration; _finish_check_migrations "$1"
}

# repo_finish_pr_body <worktree> <pr_body> <risk_notes>   The PR body with the Risk section.
repo_finish_pr_body() { _finish_risk_section "$@"; }

# repo_finish_pr_note <worktree> <base> <attached>   A line for the end of the PR body, or nothing.
repo_finish_pr_note() { _finish_media_note "$@"; }

# repo_finish_ci_gate <pr_url>   The CI gate that holds the functional tests: a maintainer approves it, or the host with FXA_GATE_APPROVE=1.
repo_finish_ci_gate() { finish_approve_functional_gate "$@"; }

# _finish_risk_section <worktree> <pr_body> <risk_notes>   The PR body with a ## Risk section after "This pull request",
# for the human reviewer: merge risk from the paths and size, rollback from what a revert cannot undo, verification from
# the runner's records. The host sets the levels (a self-rated risk reads low); the agent's notes only explain. FxA only.
_finish_risk_section() {
  local wt="$1" body="$2" notes="${3:-}" f a d files=0 adds=0 dels=0 lines=0 code=0 logic=0 m=1 r=1 v=1 areas="" why="" sec n pass=0 bad=0 ci=0 med=0
  [ -d "${wt}/packages/fxa-settings" ] || { printf '%s' "$body"; return 0; }
  add() { case ", ${areas}, " in *", $1, "*) ;; *) areas="${areas:+${areas}, }$1" ;; esac; }
  because() { case "; ${why}; " in *"; $1; "*) ;; *) why="${why:+${why}; }$1" ;; esac; }
  while IFS=$'\t' read -r a d f; do
    case "$f" in .fxa-*|ai/*|artifacts/*|"") continue ;; esac
    files=$((files + 1))
    # A lock file or a snapshot is generated: its lines say nothing about the size of the change.
    case "$f" in yarn.lock|*/yarn.lock|package-lock.json|*/package-lock.json|*.snap) ;; *) adds=$((adds + ${a//-/0})); dels=$((dels + ${d//-/0})) ;; esac
    case "$f" in *.spec.*|*.test.*|*/test/*|*/tests/*|*/__tests__/*|*/__mocks__/*|*/__snapshots__/*|*.snap|*.stories.*|packages/functional-tests/*|docs/*|*.md) continue ;; esac
    code=1
    # Only code lines size the merge risk: a long new test makes a change safer, not riskier.
    case "$f" in yarn.lock|*/yarn.lock|package-lock.json|*/package-lock.json) ;; *) lines=$((lines + ${a//-/0} + ${d//-/0})) ;; esac
    # Copy (.ftl, and email templates) and dependencies have rules of their own. A style file is UI, but its proof is a picture.
    case "$f" in
      packages/fxa-auth-server/lib/senders/*.ftl|packages/fxa-auth-server/lib/senders/*.mjml|libs/accounts/email-renderer/*.ftl|libs/accounts/email-renderer/*.mjml)
        [ "$r" -ge 2 ] || r=2; add "email copy"; because "a sent email cannot be recalled"; continue ;;
      *.ftl) add "copy"; continue ;;
      package.json|*/package.json|yarn.lock|*/yarn.lock|package-lock.json|*/package-lock.json) [ "$m" -ge 2 ] || m=2; logic=1; add "dependencies"; continue ;;
      *.css|*.scss|*.less) ;;
      *) logic=1 ;;
    esac
    case "$f" in
      packages/fxa-auth-server/lib/crypto/*|packages/fxa-auth-server/lib/tokens/*|packages/fxa-auth-server/lib/oauth/*|packages/fxa-customs-server/*|\
      packages/fxa-auth-server/lib/routes/account*|packages/fxa-auth-server/lib/routes/password*|packages/fxa-auth-server/lib/routes/session*|\
      packages/fxa-auth-server/lib/routes/totp*|packages/fxa-auth-server/lib/routes/mfa*|packages/fxa-auth-server/lib/routes/recovery*|\
      packages/fxa-auth-server/lib/routes/passkey*|packages/fxa-auth-server/lib/routes/passwordless*|packages/fxa-auth-server/lib/routes/linked-accounts*|\
      packages/fxa-auth-server/lib/routes/devices-and-sessions*|packages/fxa-auth-server/lib/routes/auth-schemes*|packages/fxa-auth-server/lib/routes/oauth*|\
      packages/fxa-auth-server/lib/routes/idp*|packages/fxa-auth-server/lib/db.ts|packages/fxa-auth-server/lib/signer*|packages/fxa-auth-server/lib/serverJWT*|\
      packages/fxa-auth-server/lib/customs*|libs/accounts/passkey/*|libs/accounts/two-factor/*|libs/accounts/recovery-phone/*|libs/accounts/oauth/*|libs/accounts/rate-limit/*)
        m=3; add "auth (sessions, tokens, 2FA, OAuth)" ;;
      packages/fxa-auth-server/lib/account-delete*) m=3; r=3; add "account deletion"; because "account deletion cannot be undone" ;;
      packages/db-migrations/*) m=3; r=3; add "the database schema"; because "a DB migration: production runs it by hand, and its reverse patch is commented out" ;;
      libs/shared/db/*|packages/fxa-shared/db/*) m=3; add "the database schema" ;;
      libs/payments/*|apps/payments/*|packages/fxa-payments-server/*|packages/fxa-auth-server/lib/payments/*|packages/fxa-auth-server/lib/routes/subscriptions*|\
      packages/fxa-shared/payments/*|packages/fxa-shared/subscriptions/*)
        m=3; [ "$r" -ge 2 ] || r=2; add "payments"; because "a charge or a processed webhook stays" ;;
      .circleci/*|.github/workflows/*) m=3; if [ "${FXA_ALLOW_CI_EDITS:-}" = 1 ]; then add "CI config, which a team admin asked for"; else add "CI"; fi ;;
      packages/fxa-content-server/server/lib/csp*|packages/fxa-content-server/server/lib/routes/post-csp*) m=3; add "CSP and security headers" ;;
      */config/*key*.json) m=3; r=3; add "key files"; because "key files change what existing tokens verify against" ;;
      packages/fxa-auth-server/lib/senders/*|packages/fxa-auth-server/lib/email/*|libs/accounts/email-renderer/*|libs/accounts/email-sender/*)
        [ "$m" -ge 2 ] || m=2; [ "$r" -ge 2 ] || r=2; add "email"; because "a sent email cannot be recalled" ;;
      */config/*|configs/*|*.env*) [ "$m" -ge 2 ] || m=2; [ "$r" -ge 2 ] || r=2; add "config"; because "a config change needs a restart" ;;
      packages/fxa-profile-server/*|libs/profile/*) [ "$m" -ge 2 ] || m=2; add "the profile server" ;;
      packages/fxa-settings/*|packages/fxa-react/*) [ "$m" -ge 2 ] || m=2; add "settings and React UI" ;;
      packages/fxa-content-server/*) [ "$m" -ge 2 ] || m=2; add "the content server" ;;
      *) add "other code" ;;
    esac
  done < <(git -C "$wt" diff --cached --numstat --no-renames 2>/dev/null)
  [ "$lines" -gt 500 ] || [ "$files" -gt 20 ] && m=3
  [ "$lines" -gt 100 ] && [ "$m" -lt 2 ] && m=2
  if [ -s "${wt}/.fxa-verify-verdict.txt" ]; then
    pass="$(sed 1d "${wt}/.fxa-verify-verdict.txt" | grep -c '^PASS ' || true)"; bad="$(sed 1d "${wt}/.fxa-verify-verdict.txt" | grep -c '^FAIL ' || true)"
    ci="$(sed 1d "${wt}/.fxa-verify-verdict.txt" | grep -c '^CI ' || true)"
  fi
  local counts; counts="${pass} check$([ "$pass" = 1 ] && echo " passes" || echo "s pass")$([ "$ci" -gt 0 ] && echo ", ${ci} left to CI")"
  local vt
  find "${wt}/.fxa-auto-media" -maxdepth 1 -type f 2>/dev/null | grep -qiE '\.(png|jpe?g|webp|gif|webm|mp4|mov)$' && med=1
  if [ "$code" = 0 ]; then vt="Strong. Only tests and docs change."
  elif [ "$bad" -gt 0 ]; then v=3; vt="Weak. ${bad} check$([ "$bad" = 1 ] || echo s) failed."
  elif [ "$pass" = 0 ]; then v=3; vt="Weak. No verify run is on record."
  # Copy or styles only: no test fails without them, so a picture of the change is the proof.
  elif [ "$logic" = 0 ] && [ "$med" = 1 ]; then vt="Strong. A copy or style change: ${counts}, and a screenshot or video shows it."
  elif [ "$logic" = 0 ]; then v=2; vt="Partial. A copy or style change: ${counts}; no screenshot shows the change."
  elif head -1 "${wt}/.fxa-verify-revert.txt" 2>/dev/null | grep -q ' proof=yes$'; then vt="Strong. A test fails without the fix (verify --revert). ${counts}."
  else v=2; vt="Partial. ${counts}; no test is shown to fail without the fix."; fi
  [ "$logic" = 1 ] && [ "$med" = 1 ] && vt="${vt} A screenshot or video is attached."
  [ -n "$areas" ] || areas="tests and docs"
  local lv=(Low Medium High) rb=(Easy Moderate Hard) vs=(Strong Partial Weak) top=$m
  [ "$r" -gt "$top" ] && top=$r; [ "$v" -gt "$top" ] && top=$v
  local rt="A plain revert; it ships on the next train."
  [ -n "$why" ] && rt="$(printf '%s' "${why:0:1}" | tr '[:lower:]' '[:upper:]')${why:1}."
  sec="## Risk

**Risk: ${lv[$((top - 1))]}** (the worst of the three below)

- Merge risk: ${lv[$((m - 1))]}. ${files} file$([ "$files" = 1 ] || echo s), +${adds} -${dels}: ${areas}.
- Rollback: ${rb[$((r - 1))]}. ${rt}
- Verification: ${vs[$((v - 1))]}. ${vt#*. }"
  n="$(printf '%s\n' "$notes" | grep -v '^[[:space:]]*$' | head -3 | cut -c1-300 | sed -E 's/^[-*][[:space:]]*//; s/^/- /')"
  [ -z "$n" ] || sec="${sec}
${n}"
  if printf '%s\n' "$body" | grep -q '^## This pull request'; then
    S="$sec" awk 'BEGIN { s = ENVIRON["S"] } in_pr && /^## / && !done { print s "\n"; done = 1 } /^## This pull request/ { in_pr = 1 } { print } END { if (!done) print "\n" s }' <<< "$body"
  else printf '%s\n\n%s\n' "$body" "$sec"; fi
}

# _finish_media_note <worktree> <base> <attached>   The host's backstop for the handoff check's media rule: an FxA
# PR that changes what a person sees, with nothing attached and no reason, says so in its body (one line, or nothing).
_finish_media_note() {
  local wt="$1" vis
  [ -d "${wt}/packages/fxa-settings" ] && [ "${3:-0}" = 0 ] || return 0
  [ -s "${wt}/.fxa-auto-media-skipped.txt" ] && return 0
  vis="$(git -C "$wt" diff --name-only --diff-filter=d "$2" HEAD 2>/dev/null \
    | grep -E '^(packages|apps|libs)/.*\.(tsx|jsx|css|scss|html|mustache|hbs|ftl|svg)$' \
    | grep -vE '(\.test\.|\.spec\.|\.stories\.|__tests__/|/tests?/|functional-tests/)' | head -1 || true)"
  [ -z "$vis" ] || printf '\n\n_No screenshot or video is attached, though this PR changes what a person sees (`%s`)._\n' "$vis"
}

# finish_approve_functional_gate <pr_url>
#   Approve the on-hold functional-tests gate on the PR's latest CircleCI
#   pipeline. Non-fatal: on any failure the gate waits for manual approval.
finish_approve_functional_gate() {
  local pr_url="${1:-}"
  [ -n "$pr_url" ] || return 0
  # The gate runs agent code in CI beside CI's secrets, so a person approves it unless the operator says otherwise.
  if [ "${FXA_GATE_APPROVE:-0}" != 1 ]; then
    echo "The functional-tests gate waits for a maintainer: review the diff, then approve it in CircleCI: ${pr_url}" >&2
    return 0
  fi

  local token; token="$(circleci_token)"
  if [ -z "$token" ]; then
    echo "No CircleCI token (CIRCLECI_TOKEN / CIRCLECI_CLI_TOKEN / ~/.circleci/cli.yml); skipping gate auto-approval." >&2
    echo "Approve it manually in the CircleCI UI for ${pr_url} if functional tests are needed." >&2
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "WARN: curl or jq missing; skipping gate auto-approval." >&2
    return 0
  fi

  local owner_repo slug branch
  owner_repo="$(printf '%s' "$pr_url" | sed -E 's#.*github\.com/([^/]+/[^/]+)/pull/.*#\1#')"
  if [ -z "$owner_repo" ] || [ "$owner_repo" = "$pr_url" ]; then
    echo "WARN: couldn't parse owner/repo from ${pr_url}; skipping gate approval." >&2
    return 0
  fi
  # Only the repos whose CI the operator trusts with agent code: the gate runs CI with its secrets.
  case " ${FXA_GATE_REPOS:-mozilla/fxa} " in *" ${owner_repo} "*) ;; *)
    echo "No gate auto-approval for ${owner_repo} (FXA_GATE_REPOS)." >&2; return 0 ;; esac
  slug="gh/${owner_repo}"
  branch="$(gh pr view "$pr_url" --json headRefName -q .headRefName 2>/dev/null)" || branch=""
  if [ -z "$branch" ]; then
    echo "WARN: couldn't resolve PR branch; skipping gate approval." >&2
    return 0
  fi

  local api="https://circleci.com/api/v2"
  local hdr="Circle-Token: ${token}"

  echo "Looking for the functional-tests approval gate on ${slug}@${branch}..." >&2
  # The pipeline for the PR's head: right after a push the newest one on the
  # branch can still be the previous push's, whose gate is already approved.
  local head; head="$(gh pr view "$pr_url" --json headRefOid -q .headRefOid 2>/dev/null || true)"
  local elapsed=0
  while [ "$elapsed" -lt 180 ]; do
    local pipeline_id
    # `|| =""` keeps a failed curl (HTTP error, DNS) from aborting under set -e.
    pipeline_id="$(curl -fsS -H "$hdr" "${api}/project/${slug}/pipeline?branch=${branch}" 2>/dev/null \
      | jq -r --arg h "$head" '[.items[] | select($h == "" or .vcs.revision == $h)][0].id // empty')" || pipeline_id=""
    if [ -n "$pipeline_id" ]; then
      local wf arid
      # Reads the first page of workflows/jobs; the PR gate sits early in the list.
      for wf in $(curl -fsS -H "$hdr" "${api}/pipeline/${pipeline_id}/workflow" 2>/dev/null \
                    | jq -r '.items[].id'); do
        local gate; gate="$(curl -fsS -H "$hdr" "${api}/workflow/${wf}/job" 2>/dev/null \
          | jq -r '.items[]
              | select(.type=="approval" and (.name | test("Functional";"i")))
              | "\(.status) \(.approval_request_id // .id)"' \
          | head -1)" || gate=""
        [ "${gate%% *}" = success ] && { echo "Functional-tests gate already approved (workflow ${wf})." >&2; return 0; }
        arid=""; [ "${gate%% *}" = on_hold ] && arid="${gate#* }"
        if [ -n "$arid" ]; then
          if curl -fsS -X POST -H "$hdr" "${api}/workflow/${wf}/approve/${arid}" >/dev/null 2>&1; then
            echo "Approved functional-tests gate (workflow ${wf})." >&2
            return 0
          fi
          echo "WARN: approve call failed for workflow ${wf}." >&2
        fi
      done
    fi
    sleep 10
    elapsed=$(( elapsed + 10 ))
  done
  echo "WARN: no on-hold functional-tests gate found within 3 minutes." >&2
  echo "      It may already be approved/running, or the gate never appeared." >&2
  echo "      If functional tests are required and not running, approve manually: ${pr_url}" >&2
  return 0
}

# _finish_check_frozen <worktree>
#   The pre-commit hook's frozen-path gate, with the script from origin, not
#   the agent's slot. GIT_DIR and GIT_WORK_TREE point it at the slot's index.
_finish_check_frozen() {
  local wt="$1" root tmp adm
  root="$(worktree_repo_root)" || return 1
  adm="$(worktree_git_ok "$wt")" || return 1
  tmp="$(mktemp -d)/check-frozen.ts"
  git -C "$root" show "origin/${FXA_WORKTREE_BASE:-main}:_scripts/check-frozen.ts" > "$tmp" 2>/dev/null || {
    echo "  WARN: no _scripts/check-frozen.ts on origin; skipping the frozen-path check." >&2
    rm -f "$tmp"; return 0
  }
  # Run from the operator's checkout with no project config: a tsconfig.json in
  # the slot can make ts-node load any file the agent wrote. A clone with no install (a private fork's
  # host clone) borrows the FxA host clone's ts-node: the check needs only Node, ts-node and TypeScript.
  local run="$root" fxa; fxa="$(pipeline_host_clone mozilla/fxa 2>/dev/null || true)"
  [ -x "$root/node_modules/.bin/ts-node" ] || { [ -n "$fxa" ] && [ -x "$fxa/node_modules/.bin/ts-node" ] && run="$fxa"; } || {
    echo "ERROR: the frozen-path check could not run: no ts-node in ${root} or in the FxA host clone. Run yarn install in ${root}, then finish again." >&2
    rm -rf "$(dirname "$tmp")"; return 1; }
  if ! (cd "$run" && GIT_DIR="$adm" GIT_WORK_TREE="$wt" TS_NODE_SKIP_PROJECT=true TS_NODE_TRANSPILE_ONLY=true \
        TS_NODE_COMPILER_OPTIONS='{"module":"commonjs","moduleResolution":"node"}' \
        npx --no-install ts-node "$tmp" >&2); then
    rm -rf "$(dirname "$tmp")"
    echo "ERROR: check:frozen (origin/main's copy) rejects this change." >&2
    return 1
  fi
  rm -rf "$(dirname "$tmp")"
}

# _finish_check_migrations <worktree>
#   A new DB migration follows the repo's pattern, and no published patch changes (skills/fxa-db-migration/check.sh,
#   the host's copy). Silent when the change has no migration. GIT_DIR points it at the slot's admin dir, as above.
_finish_check_migrations() {
  local wt="$1" adm out
  [ -d "${wt}/packages/db-migrations/databases" ] || return 0
  adm="$(worktree_git_ok "$wt")" || return 1
  out="$(GIT_DIR="$adm" GIT_WORK_TREE="$wt" bash "${SANDBOX_ROOT}/skills/fxa-db-migration/check.sh" "$wt" "origin/${FXA_WORKTREE_BASE:-main}" 2>&1)" && return 0
  printf '%s\n' "$out" >&2
  echo "ERROR: the DB migration breaks the rules above. Fix it, run /fxa-db-migration, then finish again." >&2
  return 1
}
