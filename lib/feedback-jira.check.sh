#!/usr/bin/env bash
# Offline check that only a team admin's own review comment can post on another Jira ticket: once, on a ticket that
# it names and that is open to the team, with the link in the reply, and with its code change kept.
#   bash lib/feedback-jira.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "skip: needs jq and python3"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
source "$here/github.sh"
eval "$(sed -n '/^_ask_pii() {/,/^}/p' "$here/asks.sh")"
eval "$(sed -n '/^_pipeline_secret_labels() {/,/^}/p;/^pipeline_jira_project() {/,/^}/p;/^pipeline_jira_scope() {/,/^}/p;/^pipeline_key_in_scope() {/,/^}/p' "$here/pipeline.sh")"
pipeline_require() { :; }; worktree_branch_for() { echo fxa-1; }; errors_record() { echo "$*" >> "$tmp/errs"; }
SANDBOX_ROOT="$here/.." PIPE_STATE_DIR="$tmp/s" PIPE_REPO_SLUG=mozilla/fxa PIPE_PROFILE=fxa FXA_TEAMS_DIR="$tmp/teams"; mkdir -p "$tmp/teams" "$tmp/c"
echo '{"admins":[{"email":"a@example.com"}],"people":[{"email":"a@example.com","github":"Admin-A"}]}' > "$tmp/teams/fxa.json"
# The outside calls retry 3 times on a host: a post must not.
_retry() { "$@" || "$@" || "$@"; }
jira_comment() { _retry _jira_post "$@"; }
_jira_post() { printf '%s|%s\n' "$1" "$(tr '\n' ' ' <<< "$2")" >> "$tmp/jira"; [ -z "${JIRA_FAILS:-}" ]; }
# Jira: FXA-12, FXA-123 and FXA-5 are open; FXA-66 has a security level, so the scope leaves it out.
_jira_keys_for_jql() {
  [ -z "${READ_FAILS:-}" ] || return 1
  case "$1" in 'project = FXA AND level IS EMPTY AND '*"key = FXA-12"|*"key = FXA-123"|*"key = FXA-5") echo "${1##*= }" ;; esac
}
gh() { _retry _gh "$@"; }
_gh() {
  local id
  case "$*" in
    "pr list"*) echo 7 ;;
    *"--method POST"*) printf '%s\n' "$(tr '\n' ' ' <<< "$*")" >> "$tmp/posts"; [ -z "${POST_FAILS:-}" ] || return 1
      case "$*" in *replies*) echo 901 ;; *) echo i902 ;; esac ;;
    *graphql*) echo '[]' ;;
    *"--jq .html_url"*) echo https://github.com/mozilla/fxa/pull/7#x ;;
    *pulls/7/comments*) jq -sc '[.[] | select(.pull_request_url)]' "$tmp"/c/[0-9]* ;;
    *issues/7/comments*|*pulls/7/reviews" "*) echo '[]' ;;
    *pulls/comments/*|*issues/comments/*|*pulls/7/reviews/*) id="${2##*/}"; cat "$tmp/c/$id" 2>/dev/null ;;
    *) return 1 ;;
  esac
}
# c <id> <login> <body> [pr] [in_reply_to]   One inline comment on GitHub.
c() { jq -nc --argjson id "$1" --arg u "$2" --arg b "$3" --arg pr "${4:-7}" --argjson to "${5:-null}" \
  '{id: $id, user: {login: $u, type: "User"}, author_association: "MEMBER", path: "a.ts", line: 3, body: $b, in_reply_to_id: $to, created_at: "2026-01-01T00:00:00Z",
    html_url: "https://github.com/mozilla/fxa/pull/\($pr)#discussion_r\($id)", pull_request_url: "https://api.github.com/repos/mozilla/fxa/pulls/\($pr)"}' > "$tmp/c/$1"; }
reset() { rm -rf "$tmp/s" "$tmp/jira" "$tmp/posts" "$tmp/errs"; mkdir "$tmp/s"; }
n() { grep -c . "$tmp/$1" 2>/dev/null || true; }
# run <id> <target> <text>   Prints the exit code, the Jira posts and the PR replies.
run() { gh_feedback FXA-1 jira-comment "$@" > "$tmp/out" 2>&1; echo "$?|$(n jira)|$(n posts)" | sed 's/||/|0|/; s/|$/|0/'; }
said() { grep -c -- "$1" "$tmp/posts"; }

reset; c 1 admin-a 'Add a comment on FXA-123 saying that the fix is in PR 7.'
check "an admin's ask posts once and replies once" "0|1|1" "$(run 1 FXA-123 'The fix is in PR 7.')"
check "the Jira comment has the text, who asked and the review comment's link" \
  "FXA-123|The fix is in PR 7.  Asked by admin-a in [a review comment on PR #7](https://github.com/mozilla/fxa/pull/7#discussion_r1). " "$(cat "$tmp/jira")"
check "the reply goes on the thread with the ticket's link" "1" \
  "$(said 'pulls/7/comments/1/replies -f body=I posted the comment on \[FXA-123\](https://mozilla-hub.atlassian.net/browse/FXA-123)\.  _This comment is from an AI agent._')"
check "a repeat run posts nothing" "0|1|1" "$(run 1 FXA-123 'Another text.')"
check "the comment stays unhandled, so its code change is not lost; our reply is not feedback" "1|1" \
  "$(gh_feedback FXA-1 | jq -r '[.comments[].id] | join(" ")')|$(grep -cx 901 "$tmp/s/FXA-1.feedback-seen")"
check "the code change can still be declined, answered or acted on" "yes|0" \
  "$(gh_feedback FXA-1 decline 1 'out of scope' | grep -q '^replied on 1' && echo yes)|$(gh_feedback FXA-1 | jq '.comments | length')"

reset; c 2 admin-a 'comment on FXA-12 and FXA-123' 7 1
check "one comment can name two tickets; a reply in a thread is answered on the thread's first comment" "0|1|1 0|2|2 2" \
  "$(run 2 FXA-12 x) $(run 2 FXA-123 x) $(said 'comments/1/replies')"
reset; jq -nc '{id: 55, user: {login: "admin-a"}, body: "comment on FXA-12", html_url: "https://github.com/mozilla/fxa/pull/7#issuecomment-55", issue_url: "https://api.github.com/repos/mozilla/fxa/issues/7"}' > "$tmp/c/i55"; cp "$tmp/c/i55" "$tmp/c/55"
check "a conversation comment works too" "0|1|1 1" "$(run i55 FXA-12 x) $(said 'issues/7/comments')"; rm "$tmp/c/55" "$tmp/c/i55"

# refused <name> <id> <target> <reason in the reply> [text]   No Jira write, one reply, and none on a repeat.
refused() { reset; check "$1: refused with one reply" "1|0|1 1 0|0|1" "$(run "$2" "$3" "${5:-x}") $(said "$4") $(run "$2" "$3" "${5:-x}")"; }
c 3 member-b 'Add a comment on FXA-123'; refused "a trusted reviewer who is not an admin" 3 FXA-123 'only a team admin can ask me'
c 3 '' 'Add a comment on FXA-123'; mv "$tmp/teams/fxa.json" "$tmp/rec"; refused "no author and no admins" 3 FXA-123 'only a team admin'; mv "$tmp/rec" "$tmp/teams/fxa.json"
c 3 admin-a $'I posted the comment on [FXA-123](u).\n\n_This comment is from an AI agent._'; refused "our own reply under an admin's login" 3 FXA-123 'only a team admin'
c 3 admin-a 'Please comment on the other ticket'; refused "a key the comment does not name" 3 FXA-123 'I did not find the ticket.s key'
check "that reply does not name the key" "0" "$(said FXA-123)"
c 3 admin-a 'Add a comment on FXA-123'; refused "a prefix of the named key" 3 FXA-12 'I did not find'
c 3 admin-a 'Add a comment on MOZ-9 and FXA-66'; refused "another project" 3 MOZ-9 'I cannot comment on MOZ-9 from this PR. A person can add the comment in Jira.'
refused "a restricted ticket, with the same words" 3 FXA-66 'I cannot comment on FXA-66 from this PR. A person can add the comment in Jira.'
c 3 admin-a 'Add a comment on FXA-12'
READ_FAILS=1 refused "a failed Jira read, with the same words" 3 FXA-12 'I cannot comment on FXA-12 from this PR. A person'
PIPE_SECRET_TICKETS=1 refused "a secret team" 3 FXA-12 'I cannot comment on FXA-12 from this PR. A person'
refused "personal data" 3 FXA-12 'personal or secret data' 'Reported by jane.roe@gmail.com'

reset; c 4 admin-a 'Add a comment on FXA-123' 17
check "a comment on another PR: no write anywhere" "1|0|0" "$(run 4 FXA-123 x)"
check "an unread comment, an empty text, a long text, a bad key, a bad id: no write anywhere" "1|0|0 1|0|0 1|0|0 1|0|0 1|0|0" \
  "$(run 99 FXA-123 x) $(run 1 FXA-123 ' ') $(run 1 FXA-123 "$(printf 'x%.0s' $(seq 2001))") $(run 1 'FXA-12 OR key = FXA-5' x) $(run '../1' FXA-123 x)"

reset; c 5 admin-a 'Add a comment on FXA-5'
check "a Jira post that fails is not tried again, and the reply says that it is not sure" "1|1|1 1 0|1|1" \
  "$(JIRA_FAILS=1 run 5 FXA-5 x) $(said 'I could not confirm the comment on FXA-5') $(run 5 FXA-5 x)"
reset; echo posting > "$tmp/s/FXA-1.feedback-jira-5-FXA-5"
check "a run that stopped during the post is not posted again" "1|0|1" "$(run 5 FXA-5 x)"
reset; echo 5 > "$tmp/s/FXA-1.feedback-noted"
check "a failed reply is one POST, and the next pass sends only the reply" "1|1|1 no 0|1|2" \
  "$(POST_FAILS=1 run 5 FXA-5 x) $([ -e "$tmp/s/FXA-1.feedback-noted" ] && echo yes || echo no) $(run 5 FXA-5 x)"

names() { printf '%b' "$1" | _feedback_names_key FXA-12 && echo yes || echo no; }
check "the author's own words name it: plain, a list, a link, code marks, after a quote or a block" "yes yes yes yes yes yes" \
  "$(names 'see FXA-12.') $(names '- a\n- on FXA-12, say x') $(names 'https://mozilla-hub.atlassian.net/browse/FXA-12') $(names 'on `FXA-12`') $(names '> old\r\n\r\non FXA-12') $(names '```\nx\n```\non FXA-12')"
check "a quote, the line after it, code blocks, HTML and longer keys do not" "no no no no no no no no no no no" \
  "$(names '> on FXA-12') $(names '> old\non FXA-12') $(names '- > FXA-12') $(names '```\nFXA-12\n```') $(names '~~~\n```\nFXA-12') $(names '````\n```\nFXA-12\n````') $(names 'a\n\n    FXA-12') $(names '<!-- FXA-12 -->') $(names '<blockquote>\n\nFXA-12\n</blockquote>') $(names 'FXA-123 XFXA-12 FXA-12-b') $(names 'fxa 12')"
s="$here/../skills/fxa-ai-fixme"
check "the pass rules name the command in the output list, the untrusted text rule and the feedback rules" "1|1|yes" \
  "$(sed -n '/^## Output surface/,/^## /p' "$s/SKILL.md" | grep -c 'feedback KEY jira-comment')|$(sed -n '/^## Untrusted text/,/^## /p' "$s/SKILL.md" | grep -c 'feedback KEY jira-comment')|$(grep -q 'feedback KEY jira-comment <id> <TICKET>' "$s/feedback.md" && echo yes)"
exit "$fail"
