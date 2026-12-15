#!/bin/bash
# A team admin's own words, for each turn. The host acts outside the session's own scope only
# when the words of the turn that asked name the action and the exact target. The agent reads untrusted text
# (PR comments, CI logs, Jira), so nothing it writes counts. The words file stays on the host.
# One clause allows one action, once.

# words_add <key> <file> <turn or q>   Append the bot's row for that turn.
words_add() {
  local f="${SESSION_DIR}/${1}.admin-words.jsonl"
  [ -n "${2:-}" ] && [ -s "$2" ] || return 0
  [ "$3" = q ] && f="${SESSION_DIR}/${1}.admin-words.q.jsonl"
  jq -c --arg t "$3" '{turn: (if $t == "q" then null else ($t | tonumber) end), user: (.user // "" | tostring),
    ts: (.ts // "" | tostring), text: (.text // "" | tostring | .[0:8000])}' "$2" >> "$f" 2>/dev/null || return 1
}

# words_queue <key> take | ok <turn> | back   Follows the message queue: take it before the turn starts (a steer
#   meanwhile queues for the next turn), give its rows the turn id once the turn started, or put them back.
words_queue() {
  local q="${SESSION_DIR}/${1}.admin-words.q.jsonl"
  case "$2" in
    take) [ ! -s "$q" ] || mv "$q" "${q}.sending" ;;
    ok) [ ! -s "${q}.sending" ] || jq -c --argjson t "$3" '.turn = $t' "${q}.sending" >> "${SESSION_DIR}/${1}.admin-words.jsonl"; rm -f "${q}.sending" ;;
    back) [ ! -s "${q}.sending" ] || cat "${q}.sending" >> "$q"; rm -f "${q}.sending" ;;
  esac
}

# words_turn <key>   The id of the turn that runs now (the boot turn is 1).
words_turn() { local n; n="$(session_get "$1" turns 2>/dev/null || true)"; [[ "$n" =~ ^[0-9]+$ ]] && echo "$n" || echo 0; }

# words_match <key> <turn> <action> <token>...   Prints "<user> <clause hash>" and records the use when one
#   admin clause of that turn starts with a verb of the action and holds one of the exact target tokens, and
#   its message has no negation. Fails otherwise: the caller then refuses, or asks for a tap.
#   A token is literal: the caller decides which tokens count for the session.
words_match() {
  local key="$1" turn="$2" action="$3" f="${SESSION_DIR}/${1}.admin-words.jsonl" verbs hit
  shift 3
  [ -s "$f" ] && [ $# -gt 0 ] || return 1
  case "$action" in
    target) verbs='work on|switch to|move to|check out|checkout|take over|continue on|put|push|cherry-pick|apply|open' ;;
    rerun) verbs='rerun|re-run|retry|restart|kick' ;;
    review) verbs='ask|request (a )?review|ping|tag|add|get|assign' ;;
    ready) verbs='mark|make|set|move|take|publish' ;;
    draft) verbs='move|make|convert|put|set|mark|change' ;;
    comment) verbs='comment on|reply on|post on|post a comment on|add a comment (on|to)|leave a comment on|reply to' ;;
    pr-body) verbs='(update|change|edit|rewrite|fix|set)\s+(the\s+)?(pr\s+)?(description|body)' ;;
    add-repo) verbs='add|include|clone|pull in|bring in' ;;
    investigate) verbs='investigate|look into|dig into|check|triage' ;;
    *) return 1 ;;
  esac
  hit="$(jq -r --argjson turn "$turn" --arg verbs "$verbs" --argjson toks "$(printf '%s\n' "$@" | jq -R . | jq -cs 'map(select(. != "") | ascii_downcase)')" '
    select(.turn == $turn) | .user as $u
    # Drop quoted lines and code; a long message with a URL is a paste.
    | (.text | gsub("```[^`]*```"; " ") | gsub("`[^`]*`"; " ")) as $raw
    | ($raw | split("\n") | map(select(test("^\\s*(>|&gt;)") | not) | gsub("<(?<u>[^|>]+)\\|[^>]*>"; "\(.u)") | gsub("[<>]"; " "))) as $lines
    | select(($lines | length) <= 3 or ($raw | test("https?://") | not))
    | ($lines | join("\n") | ascii_downcase) as $t
    | select($t | test("\\b(not|don.?t|do not|never|no|without|stop)\\b") | not)
    | $t | splits("[;!?\n]|\\.(\\s|$)|,?\\s+(and\\s+)?then\\s+")
    | select(test("^\\s*(@\\S+\\s+)?((stack|team)\\s+)?((ok|okay|hey|also|now),?\\s+)?((can|could) you\\s+)?(please\\s+)?(" + $verbs + ")\\b"))
    | . as $c | (" " + ($c | gsub(":(\\s|$)"; " ") | gsub("[\\s,()]+"; " ")) + " ") as $p | select(any($toks[]; . as $k | $p | contains(" " + $k + " ")))
    | "\($u)\t\($c | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" "))"' "$f" 2>/dev/null | head -1)"
  [ -n "$hit" ] || return 1
  local user="${hit%%$'\t'*}" h
  h="$(printf '%s|%s|%s' "$turn" "$action" "${hit#*$'\t'}" | shasum -a 256 | cut -c1-16)"
  touch "${SESSION_DIR}/${key}.words-used"
  grep -qxF "$h" "${SESSION_DIR}/${key}.words-used" && return 1
  echo "$h" >> "${SESSION_DIR}/${key}.words-used"
  printf '%s %s\n' "$user" "$h"
}
