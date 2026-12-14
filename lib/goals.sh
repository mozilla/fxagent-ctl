#!/usr/bin/env bash
# Goals: an admin's one-off agent runs from the fxa-agent CLI. A goal is a run row under the team's built-in Goals routine
# (on='cli', never scheduled), with the goal in heads.goal. The routine tick claims it, and each later round on its
# PR is the same row, queued again. So a goal starts no session in a way of its own.

# The goals of one admin that may be queued or at work at once.
GOALS_MOST="${GOALS_MOST:-3}"
# A sweep reads a goal's PR at most this often, for at most this long in one tick, and follows it this long.
_GOAL_EVERY_S=300 _GOAL_SWEEP_S=45 _GOAL_FOLLOW_S=$((14 * 86400))
_GOAL_STORE="ERROR: the goal store did not answer (busy or failed); nothing changed, try again"

# _goal_id <g-12>   Its run id.
_goal_id() { [[ "${1:-}" =~ ^g-([1-9][0-9]{0,8})$ ]] && echo "${BASH_REMATCH[1]}" || { echo "ERROR: a goal id looks like g-12" >&2; return 1; }; }
# _goal_view <g-12>   The goal as the API shows it.
_goal_view() {
  local v; _goal_id "$1" >/dev/null || return 1
  v="$(_ROUTINE_PY goal-show "$FXA_DB" "$1" 2>/dev/null)" || { echo "$_GOAL_STORE" >&2; return 1; }
  [ "$v" != null ] || { echo "ERROR: no goal $1" >&2; return 1; }
  printf '%s\n' "$v"
}
# _goal_in <team> <command>...   Run it with that team's profile loaded, in its own shell.
_goal_in() { ( [ "$1" = "${PIPE_PROFILE:-}" ] || { pipeline_load "$1" >/dev/null 2>&1 && export FXA_PIPELINE="$1"; } || { echo "ERROR: team $1 does not load" >&2; exit 1; }; shift; "$@" ); }

# _goal_facts   The loaded team's caps that a goal may only lower, as JSON.
_goal_facts() {
  jq -nc --arg r "${PIPE_REVIEW_ROUNDS:-2}" --arg u "${PIPE_TEAM_USD_RUN:-}" --arg b "${PIPE_BASE_BRANCH:-main}" \
    '{rounds: ($r | tonumber), max_usd: ($u | tonumber? // null), base: $b}'
}

# _goal_routine <team> <env>   The id of the team's Goals routine in that env, made on the first goal.
_goal_routine() {
  local d='{"name":"Goals","on":"cli","template":"blank","mode":"pr"}'
  db_value "INSERT INTO routines (id, team, data, env, created_by, updated_at, saved_at)
      SELECT max(coalesce((SELECT max(id) FROM routines), 0), coalesce((SELECT max(routine_id) FROM routine_runs), 0)) + 1,
      $(db_q "$1"), json($(db_q "$d")), $(db_q "$2"), 'host', $(date +%s), $(_routine_now)
      WHERE NOT EXISTS (SELECT 1 FROM routines WHERE team = $(db_q "$1") AND env = $(db_q "$2") AND json_extract(data, '\$.on') = 'cli');
      SELECT min(id) FROM routines WHERE team = $(db_q "$1") AND env = $(db_q "$2") AND json_extract(data, '\$.on') = 'cli';"
}

# goal_create <team> <request file> [--dry-run]   Check a goal and queue its run; answers it as JSON. The same key from the same
# admin within 24 h answers the first goal. The limit and the key are in the INSERT, so two calls at once keep both.
goal_create() {
  local team="${1:-}" file="${2:-}" dry="${3:-}" env="${ROUTINES_ENV:-live}" d out rc=0 why now rid who key n cfg goal repo head heads='{}'
  [[ "$team" =~ ^[a-z][a-z0-9-]{1,30}$ ]] && [ -f "$file" ] && [[ "$dry" =~ ^(--dry-run)?$ ]] && [[ "$env" =~ ^(live|dev)$ ]] \
    || { echo "usage: goal create <team> <file> [--dry-run]" >&2; return 1; }
  who="$(_teams_actor)"; [ -n "$who" ] || { echo "ERROR: a goal needs the person who asks" >&2; return 1; }
  why="$(_routine_team_state "$team")"; [ -n "$why" ] || { echo "ERROR: no team ${team}" >&2; return 1; }
  d="$(mktemp -d "${TMPDIR:-/tmp}/fxa-goal.XXXXXX")" || return 1
  { _routine_profile "$team" > "$d/profile" && [ -s "$d/profile" ] && _goal_in "$team" _goal_facts > "$d/facts"; } 2>/dev/null \
    || { rm -rf "$d"; echo "ERROR: team ${team} does not load" >&2; return 1; }
  out="$(_ROUTINE_PY goal "$file" "$team" --profile "$d/profile" --index "${FXA_TEAMS_DIR:-/nonexistent}/index.json" \
    --bot-env "${FXA_BOT_ENV:-${SANDBOX_ROOT}/../fxa-agent-bot/.env}" --facts "$d/facts" --env "$env")" || rc=$?
  rm -rf "$d"; [ "$rc" = 0 ] || return 1
  now="$(_routine_now)"; cfg="$(jq -c .config <<< "$out")"
  why="$(_routine_team_why "$team" "$now")"; [ -z "$why" ] || { echo "ERROR: the goal cannot start: ${why}" >&2; return 1; }
  local tk; tk="$(jq -r '.goal.jira // ""' <<< "$out")"
  [ -z "$tk" ] || _goal_in "$team" pipeline_key_in_scope "$tk" 2>/dev/null || { echo "jira: ${tk} is not in team ${team}'s Jira scope" >&2; return 1; }
  [ -z "$dry" ] || { jq -c --arg t "$team" '{dry_run: true, team: $t, config, goal: (.goal | del(.n, .key))}' <<< "$out"; return 0; }
  # The commit each repo starts at, for the record: the boot reads the branch again.
  for repo in $(jq -r '.repos[]' <<< "$cfg"); do
    head="$(_routine_head "$repo" "" "$team")" || { echo "ERROR: cannot read the head of ${repo}" >&2; return 1; }
    heads="$(jq -c --arg s "$repo" --arg h "$head" '. + {($s): {start: null, head: $h}}' <<< "$heads")"
  done
  rid="$(_goal_routine "$team" "$env")" && [[ "$rid" =~ ^[1-9][0-9]*$ ]] || { echo "$_GOAL_STORE" >&2; return 1; }
  key="$(jq -r '.goal.key // ""' <<< "$out")"; [ -n "$key" ] || key="$(openssl rand -hex 12)"
  goal="$(jq -c --arg k "$key" --argjson now "$now" '.goal + {key: $k, created: $now}' <<< "$out")"
  local same="routine_id = ${rid} AND actor = $(db_q "$who") AND json_extract(heads, '\$.goal.key') = $(db_q "$key") AND json_extract(heads, '\$.goal.created') > $((now - 86400))"
  n="$(db_value "INSERT OR IGNORE INTO routine_runs (routine_id, period, trigger, actor, state, config, heads, started_at)
      SELECT ${rid}, $(db_q "goal-${now}-$(openssl rand -hex 4)"), 'cli', $(db_q "$who"), 'queued', json($(db_q "$cfg")),
      json_set($(db_q "$heads"), '\$.goal', json($(db_q "$goal"))), ${now}
      WHERE NOT EXISTS (SELECT 1 FROM routine_runs WHERE ${same})
        AND (SELECT count(*) FROM routine_runs WHERE actor = $(db_q "$who") AND trigger = 'cli' AND state IN (${_ROUTINE_LIVE_STATES})) < ${GOALS_MOST};
      SELECT changes() || '|' || coalesce((SELECT max(id) FROM routine_runs WHERE ${same}), 0);")" || n=""
  [[ "$n" =~ ^[01]\|[0-9]+$ ]] || { echo "$_GOAL_STORE" >&2; return 1; }
  [ "${n#*|}" != 0 ] || { echo "ERROR: you have ${GOALS_MOST} goals in progress. Wait for one to end, or stop one." >&2; return 1; }
  [ "${n%%|*}" = 0 ] || _teams_audit_note goal-start "$team" "goal g-${n#*|}"
  _goal_view "g-${n#*|}"
}

# _goal_queue <run> <kind> <text> <data> [counter]   Queue the goal's next turn on the same row. text is an admin's words, data
# is GitHub text. One guarded UPDATE on an ended run, so a second caller, or the sweep, queues nothing.
# clean: the last turn shipped or changed nothing, so the next one starts at the PR's head.
_goal_queue() {
  local now n s from=""; now="$(_routine_now)"
  # The last session whose record is kept: one that could not start left none.
  for s in $(db_value "SELECT coalesce(session, ''), coalesce(json_extract(heads, '\$.goal.next.from'), '') FROM routine_runs WHERE id = $1;" | tr '|' ' '); do
    session_exists "$s" && { from="$s"; break; }
  done
  n="$(db_value "UPDATE routine_runs SET state = 'queued', started_at = ${now}, ended_at = NULL, reason = NULL, report = NULL, session = NULL,
      heads = json_set(json_remove(heads, '\$.goal.stage', '\$.goal.why', '\$.goal.wait'), '\$.goal.cost', coalesce(cost_usd, 0),
        '\$.goal.next', json_object('kind', $(db_q "$2"), 'text', $(db_q "$3"), 'data', $(db_q "$4"), 'by', $(db_q "$([ -n "$3" ] && _teams_actor)"),
          'from', nullif($(db_q "$from"), ''), 'pr', pr_url, 'clean', json(iif(pr_url IS NOT NULL AND state IN ('ok', 'nochange'), 'true', 'false')))
        $([ -z "${5:-}" ] || echo ", '\$.goal.n.$5', coalesce(json_extract(heads, '\$.goal.n.$5'), 0) + 1"))
      WHERE id = $1 AND trigger = 'cli' AND state NOT IN (${_ROUTINE_LIVE_STATES}); SELECT changes();")" || n=""
  case "$n" in 1) ;; 0) echo "ERROR: goal g-$1 is at work; try again when its turn ends" >&2; return 1 ;; *) echo "$_GOAL_STORE" >&2; return 1 ;; esac
}
# _goal_stage <run> <stage> [why]   The state of a goal whose run ended. Nothing when a new turn took the row meanwhile.
_goal_stage() {
  db_exec "UPDATE routine_runs SET heads = json_set(heads, '\$.goal.stage', $(db_q "$2"), '\$.goal.why', $(db_q "${3:-}")) WHERE id = $1 AND state NOT IN (${_ROUTINE_LIVE_STATES});" >/dev/null
}

# goal_act <reply|resume|round|interrupt|stop|ready> <g-12> [<text file>] [--kind ci|review|rebase]   An admin's action.
goal_act() {
  local act="$1" v run team sess state text="" kind="" w who; shift
  v="$(_goal_view "${1:-}")" || return 1; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --kind) kind="${2:-}"; [[ "$kind" =~ ^(ci|review|rebase)$ ]] || { echo "ERROR: --kind must be ci, review or rebase" >&2; return 1; }; shift 2 ;;
      *) [ -f "$1" ] || { echo "ERROR: unknown option $1" >&2; return 1; }; text="$(cat "$1")"; shift ;;
    esac
  done
  [ "$(printf '%s' "$text" | wc -c)" -le 16384 ] || { echo "ERROR: the text is over 16 KB" >&2; return 1; }
  run="$(jq -r '.id[2:]' <<< "$v")" team="$(jq -r .team <<< "$v")" sess="$(jq -r '.session // ""' <<< "$v")" state="$(jq -r .state <<< "$v")"
  who="$(_teams_actor)"; who="${who%%@*}"
  local live=""; [[ "$state" =~ ^(queued|working|round)$ ]] && live=1
  case "$act" in
    reply|round)
      [ "$act" = round ] || [ -n "${text//[[:space:]]/}" ] || { echo "ERROR: the reply is empty" >&2; return 1; }
      if [ -n "$live" ]; then
        [ "$act" = reply ] || { echo "ERROR: goal g-${run} is at work; try again when its turn ends" >&2; return 1; }
        [ "$state" != queued ] && [ -n "$sess" ] && session_live "$sess" || { echo "ERROR: goal g-${run} has no session yet; try again in a minute" >&2; return 1; }
        w="$(mktemp -d "${TMPDIR:-/tmp}/fxa-goal.XXXXXX")"; printf '%s\n' "$text" > "$w/m"
        _goal_words "$who" "$text" > "$w/words"
        local rc=0; _goal_in "$team" cmd_steer "$sess" --message-file "$w/m" --admin-words-file "$w/words" --from-name "$who" >/dev/null || rc=$?
        rm -rf "$w"; [ "$rc" = 0 ] || return 1
      else
        _goal_can_start "$v" || return 1
        if [ "$act" = round ]; then
          [ -n "$(jq -r '.pr_url // ""' <<< "$v")" ] || { echo "ERROR: goal g-${run} has no PR; use goal reply or goal resume" >&2; return 1; }
          local most data=""; most="$(_goal_in "$team" _goal_admin_rounds)" || return 1
          [ "$(jq -r .rounds.admin <<< "$v")" -lt "$most" ] || { echo "ERROR: goal g-${run} used its ${most} admin rounds" >&2; return 1; }
          [ "$kind" != ci ] || data="$(_goal_in "$team" session_pr_status "$sess" 2>/dev/null | _goal_ci_text)" || data=""
          _goal_queue "$run" "${kind:-round}" "$text" "$data" admin || return 1
        else _goal_queue "$run" reply "$text" "" || return 1; fi
      fi ;;
    resume)
      [ -z "$live" ] || { echo "ERROR: goal g-${run} is at work" >&2; return 1; }
      _goal_can_start "$v" || return 1
      _goal_queue "$run" resume "$text" "" || return 1 ;;
    interrupt)
      [ -n "$sess" ] && [ -n "$live" ] && session_live "$sess" || { echo "ERROR: goal g-${run} has no turn to interrupt" >&2; return 1; }
      _goal_in "$team" _goal_interrupt "$sess" >/dev/null || return 1 ;;
    stop)
      if [ -n "$live" ]; then routine_stop "$team" "$(db_value "SELECT routine_id FROM routine_runs WHERE id = ${run};")" "$run" >/dev/null || return 1
      else
        case "$state" in pr-open|needs-you) ;; *) echo "ERROR: goal g-${run} is ${state} already" >&2; return 1 ;; esac
        _goal_stage "$run" stopped "stopped by a team admin" || { echo "$_GOAL_STORE" >&2; return 1; }
      fi ;;
    ready)
      [ -n "$(jq -r '.pr_url // ""' <<< "$v")" ] && [ -n "$sess" ] || { echo "ERROR: goal g-${run} has no PR" >&2; return 1; }
      w="$(_goal_in "$team" _ask_gh "$sess" ready "$(jq -r .pr_url <<< "$v")")" || { echo "ERROR: ${w:-GitHub did not answer}" >&2; return 1; } ;;
    *) echo "ERROR: unknown goal action ${act}" >&2; return 1 ;;
  esac
  _teams_audit_note "goal-${act}" "$team" "goal g-${run}"
  _goal_view "g-${run}"
}
_goal_interrupt() { runtime_load && session_interrupt "$1"; }
# _goal_words <who> <text>   The row that marks a turn's words as a team admin's (lib/turn-words.sh).
_goal_words() { jq -nc --arg u "$1" --arg ts "$(_routine_now)" --arg t "$2" '{user: $u, ts: $ts, text: $t}'; }
# _goal_can_start <view>   An ended goal may take a new turn: its PR is not over, and its team may run now.
_goal_can_start() {
  local why; why="$(jq -r .state <<< "$1")"
  case "$why" in merged|closed) echo "ERROR: the goal's PR is ${why}; start a new goal" >&2; return 1 ;; esac
  why="$(_routine_team_why "$(jq -r .team <<< "$1")" "$(_routine_now)")"
  [ -z "$why" ] || { echo "ERROR: the goal cannot go on now: ${why}" >&2; return 1; }
}
_goal_admin_rounds() { echo "${PIPE_ADMIN_REVIEW_ROUNDS:-10}"; }
# _goal_ci_text   The failing checks of a session_pr_status answer on stdin. The boot adds the log of each CI link it finds.
_goal_ci_text() { jq -r '"Failing checks: " + ((.failing // []) | join(", ")), (.links // [])[:5][]' 2>/dev/null; }

# _goal_feedback <run> <PR slug> <branch>   The PR's new trusted comments, as `feedback` reads them for a ticket: the same trust,
# the same quiet time and the same seen list, under the goal's name.
_goal_feedback() {
  local PIPE_REPO_SLUG="$2" _gb="$3" goal="goal-$1"; shift 3
  ( worktree_branch_for() { printf '%s\n' "$_gb"; }; mkdir -p "$PIPE_STATE_DIR"; gh_feedback "$goal" "$@" )
}

# _goal_round_why <kind> <json of the goal> <pr status> <admin cap>   Why this kind of round may not run (its cap, or the same
# head again), or nothing.
_goal_round_why() {
  jq -nr --arg k "$1" --argjson g "$2" --argjson p "$3" --argjson a "$4" --argjson reb "${_FXA_REBASE_CAP:-5}" --argjson live "${PIPE_REVIEW_ROUNDS:-2}" '
    ($g.n // {}) as $n | ([$g.rounds // $live, $live] | min) as $r
    | if $k == "admin" then (if ($n.admin // 0) >= $a then "a team admin commented, and the \($a) admin rounds are used" else "" end)
      elif $k == "rebase" then (if ($n.rebase // 0) >= $reb then "the PR conflicts with its base, and the \($reb) rebases are used"
        elif $g.did == "rebase:\($p.head)" then "the PR still conflicts with its base after a rebase round" else "" end)
      elif $k == "ci" and $g.did == "ci:\($p.head)" then "CI still fails, and the last round changed nothing"
      elif ($n.review // 0) >= $r then (if $k == "ci" then "CI fails" else "reviewers commented" end) + ", and the \($r) automatic rounds are used"
      else "" end'
}

# _goal_follow <row json> <now>   One look at the PR of an ended goal: its end, or its next round, inside the caps. In the team's
# own shell. Order: a team admin's comment, a reviewer's, a conflict, then red CI. Anything unread waits for the next look.
_goal_follow() {
  local r="$1" now="$2" run g sess url slug branch st fb kind="" data="" ids="" why="" did="" counter
  run="$(jq -r .id <<< "$r")" g="$(jq -c '.goal | fromjson' <<< "$r")" sess="$(jq -r '.session // ""' <<< "$r")" url="$(jq -r .pr_url <<< "$r")"
  # A goal that waits for a person gets no round, but a merge or a close still ends it.
  local waits; waits="$(jq -r 'select(.goal | fromjson | .stage == "needs-you") // select(.state != "ok" and .state != "nochange") | 1' <<< "$r")"
  session_exists "$sess" || { [ -n "$waits" ] || _goal_stage "$run" needs-you "the last session's record is gone, so I no longer follow the PR"; return 0; }
  [ $((now - $(jq -r '.created // 0' <<< "$g"))) -lt "$_GOAL_FOLLOW_S" ] || { _goal_stage "$run" needs-you "I followed the PR for 14 days"; return 0; }
  st="$(session_pr_status "$sess" "$url" 2>/dev/null)" && [ -n "$st" ] && [ "$st" != null ] || return 0
  case "$(jq -r .state <<< "$st")" in
    MERGED) _goal_stage "$run" merged; return 0 ;;
    CLOSED) _goal_stage "$run" closed; return 0 ;;
    OPEN) ;;
    *) return 0 ;;
  esac
  [ -z "$waits" ] || return 0
  slug="$(cut -d/ -f4-5 <<< "$url")"; branch="$(trees_from_get "$sess" branch)"; branch="${branch:-$sess}"
  fb="$(_goal_feedback "$run" "$slug" "$branch" 2>/dev/null)" && [ -n "$fb" ] || return 0
  if [ "$(jq '.comments | length' <<< "$fb")" -gt 0 ]; then
    kind=review; ! jq -e 'any(.comments[]; .admin == true)' <<< "$fb" >/dev/null || kind=admin
    ids="$(jq -r '.comments[].id' <<< "$fb" | tr '\n' ' ')"
    data="$(jq -r '.comments[] | "- \(.author)\(if .path then " on \(.path):\(.line // "")" else "" end): \(.body[0:4000])"' <<< "$fb" | head -c 30000 | iconv -c -f utf-8 -t utf-8)"
  elif jq -e .waiting <<< "$fb" >/dev/null; then return 0
  elif [ "$(jq -r .mergeable <<< "$st")" = CONFLICTING ]; then kind=rebase
  elif [ "$(jq -r .ci <<< "$st")" = fail ] && [ "$(jq -r .running <<< "$st")" = false ]; then
    # A failure outside the change is rerun once for each head; only then the agent looks at it.
    session_ci_rerun "$sess" >/dev/null 2>&1 && return 0
    kind=ci; data="$(_goal_ci_text <<< "$st")"
  fi
  if [ -z "$kind" ]; then
    [ "$(jq -r '.until // ""' <<< "$g"):$(jq -r .ci <<< "$st")" != green:pass ] || _goal_stage "$run" done "CI passes"
    return 0
  fi
  why="$(_goal_round_why "$kind" "$g" "$st" "${PIPE_ADMIN_REVIEW_ROUNDS:-10}")" || return 0
  [ -z "$why" ] || { _goal_stage "$run" needs-you "$why"; return 0; }
  # The team's pause and its budget hold a round: the next look tries again.
  [ -z "$(_routine_team_why "$PIPE_PROFILE" "$now")" ] || return 0
  case "$kind" in ci) counter=review ;; *) counter="$kind" ;; esac
  _goal_queue "$run" "$kind" "" "$data" "$counter" 2>/dev/null || return 0
  did="${kind}:$(jq -r .head <<< "$st")"
  db_exec "UPDATE routine_runs SET heads = json_set(heads, '\$.goal.did', $(db_q "$did")) WHERE id = ${run};" >/dev/null || true
  # shellcheck disable=SC2086  # one id a word
  [ -z "$ids" ] || _goal_feedback "$run" "$slug" "$branch" ack $ids >/dev/null 2>&1 || true
  echo "goal g-${run}: ${kind} round queued"
}

# goal_sweep <live|dev> <now>   Follow the PR of each goal that ended with one. The goal that waited longest goes first.
goal_sweep() {
  local rows r t0=$SECONDS run
  rows="$(db_json "SELECT r.id, t.team, r.state, r.session, r.pr_url, r.heads->'goal' AS goal FROM routine_runs r JOIN routines t ON t.id = r.routine_id
    WHERE t.env = $(db_q "$1") AND r.trigger = 'cli' AND r.state IN ('ok', 'nochange', 'report', 'failed') AND r.pr_url IS NOT NULL
      AND (json_extract(r.heads, '\$.goal.stage') IS NULL OR json_extract(r.heads, '\$.goal.stage') = 'needs-you')
      AND ((json_extract(r.heads, '\$.goal.stage') IS NULL AND r.state IN ('ok', 'nochange')) OR json_extract(r.heads, '\$.goal.created') > $(($2 - _GOAL_FOLLOW_S)))
      AND json_extract(r.heads, '\$.goal.until') != 'pr' AND coalesce(json_extract(r.heads, '\$.goal.swept'), 0) <= $(($2 - _GOAL_EVERY_S))
    ORDER BY coalesce(json_extract(r.heads, '\$.goal.swept'), 0), r.id;")" || return 1
  while IFS= read -r r; do
    [ -n "$r" ] && [ $((SECONDS - t0)) -lt "$_GOAL_SWEEP_S" ] || continue
    run="$(jq -r .id <<< "$r")"
    # One UPDATE takes the look, so two ticks at once read GitHub once.
    [ "$(db_value "UPDATE routine_runs SET heads = json_set(heads, '\$.goal.swept', $2) WHERE id = ${run} AND coalesce(json_extract(heads, '\$.goal.swept'), 0) <= $(($2 - _GOAL_EVERY_S)); SELECT changes();")" = 1 ] || continue
    _goal_in "$(jq -r .team <<< "$r")" _goal_follow "$r" "$2" </dev/null || true
  done < <(jq -c '.[]' <<< "$rows")
}

# _goal_reviewers <run> <session> <PR url>   Ask the goal's reviewers once, when its PR opens.
_goal_reviewers() {
  local who; who="$(db_value "UPDATE routine_runs SET heads = json_set(heads, '\$.goal.asked', 1) WHERE id = $1 AND trigger = 'cli' AND json_extract(heads, '\$.goal.asked') IS NULL
    AND json_extract(heads, '\$.goal.reviewers') IS NOT NULL; SELECT CASE WHEN changes() = 1 THEN (SELECT group_concat(value, ' ') FROM json_each((SELECT heads FROM routine_runs WHERE id = $1), '\$.goal.reviewers')) END;")" || return 0
  # shellcheck disable=SC2086  # one login a word
  [ -z "$who" ] || _ask_gh "$2" request-review "$3" $who >/dev/null 2>&1 \
    || errors_record routine goal_reviewers "$2" "goal g-$1" "could not ask the reviewers of the PR" "" 2>/dev/null || true
}

# goal_events <g-12>   The goal and its conversation, as JSON. A session's first message is the host's frame around the admin's
# words, so it shows the words, or what the round is for.
goal_events() {
  local v sess hist="[]"; v="$(_goal_view "$1")" || return 1
  sess="$(jq -r '.session // ""' <<< "$v")"
  # A session that did not start yet has no record: the one before it holds the conversation.
  [ -z "$sess" ] || ! session_exists "$sess" || hist="$(session_history "$sess")" || return 1
  # Through a file: one argument holds at most 128 KB on Linux.
  jq -c --slurpfile h <(printf '%s' "$hist") '. as $g | {goal: ($g | del(.report)), events: [$h[0][] | (.text // "") as $t
    | if .role == "user" and ($t | test("^This run works on a goal that an admin of team ")) then
        ($t | capture("This is a later turn on the same goal\\. (?<r>[^\n]*)") // null) as $r
        | ($t | capture("The admin.s words are between the (?<f>goal-[0-9a-f]+) tags\\.[^\n]*\n(They are[^\n]*\n)?<goal-[0-9a-f]+>\n(?<w>(.|\n)*?)\n</goal-[0-9a-f]+>") // null) as $w
        | {at, key, role: (if $w then "user" else "host" end), text: ($w.w // $r.r // $g.text)} + (if $w then {name: ($g.asker | split("@")[0])} else {} end)
      else {at, key, role, text} + (if .name then {name} else {} end) end]}' <<< "$v"
}

# goal_diff <g-12>   The change so far, as JSON: the runner's working diff while a session is live, else the PR's diff.
goal_diff() {
  local v sess url d=""; v="$(_goal_view "$1")" || return 1
  sess="$(jq -r '.session // ""' <<< "$v")" url="$(jq -r '.pr_url // ""' <<< "$v")"
  if [ -n "$sess" ] && session_live "$sess"; then
    d="$(_goal_in "$(jq -r .team <<< "$v")" cmd_diff "$sess" 2>/dev/null)" || d=""
    printf '%s' "${d:0:1000000}" | jq -Rsc '{from: "runner", diff: .}'; return 0
  fi
  [ -n "$url" ] || { echo "ERROR: goal $1 has no PR and no live session, so there is no diff" >&2; return 1; }
  d="$(_goal_in "$(jq -r .team <<< "$v")" gh pr diff "$url" 2>/dev/null)" || { echo "ERROR: GitHub did not give the diff of ${url}" >&2; return 1; }
  printf '%s' "${d:0:1000000}" | jq -Rsc '{from: "pr", diff: .}'
}

cmd_goal() {
  _db_ready || return 1
  case "${1:-}" in
    create) shift; goal_create "$@" ;;
    show) _goal_view "${2:-}" ;;
    events) goal_events "${2:-}" ;;
    diff) goal_diff "${2:-}" ;;
    reply|resume|round|interrupt|stop|ready) goal_act "$@" ;;
    *) echo "usage: fxa-sandbox-ctl goal create <team> <file> [--dry-run] | show|events|diff <g-id> | reply <g-id> <text file> | resume|round <g-id> [<text file>] [--kind ci|review|rebase] | interrupt|stop|ready <g-id>" >&2; return 1 ;;
  esac
}
