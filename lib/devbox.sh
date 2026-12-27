#!/bin/bash
# A developer sandbox (the fxagent CLI, cli/): a GCE runner with the team's repo, no agent and no agent credential.
# Its record is a session record with source "dev", so the reaper leaves its VM alone. The dashboard decides who
# may start one (POST /api/sandboxes); this file trusts --owner.

FXA_DEVBOX_IDLE_SECONDS="${FXA_DEVBOX_IDLE_SECONDS:-1800}"
FXA_DEVBOX_MAX_SECONDS="${FXA_DEVBOX_MAX_SECONDS:-14400}"

_devbox_rows() { jq -c 'select(.source == "dev")' "$SESSION_DIR"/agent-*.json 2>/dev/null || true; }
# _devbox_live <jq filter>   How many live developer sandboxes match.
_devbox_live() { _devbox_rows | jq -s "[.[] | select(.state == \"starting\" or .state == \"active\") | select($1)] | length" --arg o "${2:-}"; }

# cmd_devbox up --owner <email> --key-file <public key> | list --owner <email> | down <name> --owner <email>
cmd_devbox() {
  local sub="${1:-}" owner="" keyf="" key=""; shift || true
  while [ $# -gt 0 ]; do case "$1" in
    --owner) owner="$(tr '[:upper:]' '[:lower:]' <<< "${2:-}")"; shift; shift || true ;;
    --key-file) keyf="${2:-}"; shift; shift || true ;;
    agent-*) key="$1"; shift ;;
    *) echo "ERROR: unknown devbox option: $1" >&2; return 2 ;; esac; done
  [[ "$owner" =~ ^[a-z0-9._%+-]+@[a-z0-9.-]+$ ]] || { echo "ERROR: devbox needs --owner <email>" >&2; return 2; }
  case "$sub" in
    list) _devbox_rows | jq -sc --arg o "$owner" --argjson idle "$FXA_DEVBOX_IDLE_SECONDS" '[.[] | select(.owner == $o and (.state == "starting" or .state == "active" or (.created // 0) > now - 86400))
        | {name: .key, team: .profile, state, why: (.why // ""), created: (.created | floor), expires: (.expires // null), idle_seconds: $idle}] | sort_by(-.created)' ;;
    down) # The same answer for a missing one and another person's.
      _session_key "$key" && [ "$(session_get "$key" source)" = dev ] && [ "$(session_get "$key" owner)" = "$owner" ] || { echo "ERROR: you have no sandbox ${key}" >&2; return 1; }
      if session_live "$key"; then session_stop "$key" "stopped by its owner" >&2 || { echo "ERROR: ${key} did not stop; the controller tries again" >&2; return 1; }; fi
      echo "${key} stopped" ;;
    up) _devbox_up "$owner" "$keyf" ;;
    *) echo "usage: devbox up --owner <email> --key-file <file> | list --owner <email> | down <name> --owner <email>" >&2; return 2 ;;
  esac
}

_devbox_up() {
  local owner="$1" pub="" key why n
  [ -f "$2" ] && pub="$(awk 'NR == 1 { print $1, $2 }' "$2")"
  # It goes into a shell command and authorized_keys, so only an ed25519 key's exact form passes.
  [[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/]{68}$ ]] || { echo "ERROR: --key-file must hold an ed25519 public key" >&2; return 2; }
  [ "$FXA_VM_BACKEND" = gce ] || { echo "ERROR: a sandbox runs on gce only" >&2; return 1; }
  [ -n "${PIPE_REPO_SLUG:-}" ] || { echo "ERROR: the team ${PIPE_PROFILE:-} has no repo" >&2; return 1; }
  if why="$(sessions_paused)"; then echo "ERROR: sandboxes are paused by the operator: ${why}" >&2; return 1; fi
  mkdir -p "$SESSION_DIR"
  for n in $(seq 60); do _session_lock .task-cap && break; [ "$n" -lt 60 ] || { echo "ERROR: another start holds the lock; try again" >&2; return 1; }; sleep 0.5; done
  if [ "$(_devbox_live '.owner == $o' "$owner")" -ge "${FXA_DEVBOX_MAX_PERSON:-1}" ]; then why="you already have a sandbox: stop it first (fxagent down)"
  elif [ "$(_devbox_live '.profile == $o' "${PIPE_PROFILE:-fxa}")" -ge "${FXA_DEVBOX_MAX_TEAM:-2}" ]; then why="the team ${PIPE_PROFILE:-fxa} already has ${FXA_DEVBOX_MAX_TEAM:-2} sandboxes"
  else why=""; fi
  [ -z "$why" ] || { _session_unlock .task-cap; echo "ERROR: ${why}" >&2; return 1; }
  key="agent-$(openssl rand -hex 4)"
  jq -n --arg key "$key" --arg owner "$owner" --arg env "${FXA_ENV:-}" --arg profile "${PIPE_PROFILE:-fxa}" --arg base "${PIPE_BASE_BRANCH:-main}" --arg pub "$pub" \
    '{key: $key, owner: $owner, source: "dev", branch: $key, base: $base, profile: $profile, state: "starting", turns: "0", memory: "off", dev_key: $pub,
      created: now, last_activity: now} + (if $env != "" then {env: $env} else {} end)' > "$(_session_file "$key")"
  _session_unlock .task-cap
  _session_db_sync "$key"
  nohup "$0" --backend gce --pipeline "${PIPE_PROFILE:-fxa}" devbox-boot "$key" >> "${SESSION_DIR}/${key}.log" 2>&1 < /dev/null &
  session_set "$key" job_pid "$!"
  echo "$key"
}

# _devbox_fail <key> <why>   A person reads the reason in fxagent.
_devbox_fail() { echo "ERROR: $2" >&2; [ "$(session_get "$1" state)" = stopped ] || session_set "$1" state failed why "$2"; return 1; }

cmd_devbox_boot() {
  local key="$1" dir name root base sha ip exp rec
  _session_key "$key" && [ "$(session_get "$key" source)" = dev ] && [ "$(session_get "$key" state)" = starting ] || { echo "ERROR: ${key} is not a new developer sandbox" >&2; return 1; }
  name="$(worktree_branch_for "$key")"; dir="$(session_run_dir "$key")"; base="${PIPE_BASE_BRANCH:-main}"
  pipeline_ensure_clone && root="$(worktree_repo_root)" && _retry git -C "$root" fetch --quiet origin "$base" && sha="$(git -C "$root" rev-parse "origin/${base}")" \
    || { _devbox_fail "$key" "could not fetch ${base} of ${PIPE_REPO_SLUG}"; return 1; }
  session_set "$key" base_sha "$sha"
  mkdir -p "$dir"; worktree_copy_secrets "$dir" 2>/dev/null || echo "WARN: could not copy the stack's secret files" >&2
  # From before the create: GCE counts its limit from the create, so the record never outlives the VM.
  exp=$(( $(date +%s) + FXA_DEVBOX_MAX_SECONDS ))
  # A fixed runtime: agent_run stops before it uses one (FXA_DEVBOX).
  export FXA_DEVBOX=1 FXA_AGENT_RUNTIME=claude FXA_SESSION_MODE=1
  GIT_CEILING_DIRECTORIES="$SESSION_DIR" FXA_PIN_SHA="$sha" FXA_PIN_BASE_SHA="$sha" FXA_PIN_BRANCH="$key" FXA_GCE_MAX_RUN_SECONDS="$FXA_DEVBOX_MAX_SECONDS" \
    agent_run "$dir" "$name" "" || { rm -rf "$dir"; _devbox_fail "$key" "the sandbox did not start"; return 1; }
  rm -rf "$dir"
  # The exclude lines: what the stack writes is not the person's edit, so it does not stop a sync.
  if ! { vm_exec "$name" sudo -u agent bash -c "echo 'restrict,pty,port-forwarding $(session_get "$key" dev_key)' >> /home/agent/.ssh/authorized_keys
      cd /workspace && printf '%s\n' '.fxa-*' /packages/fxa-content-server/app/styles/main.css >> \"\$(git rev-parse --git-path info/exclude)\"" \
      && ip="$(_gce_zone instances describe "$(vm_name "$name")" --format 'value(networkInterfaces[0].networkIP)')" && [[ "$ip" =~ ^10\.[0-9.]+$ ]]; }; then
    agent_stop "$name" >&2 || true; _devbox_fail "$key" "could not set up the connection"; return 1
  fi
  # desktop_open: session_stop then removes the gateway's record.
  session_set "$key" desktop_open 1 expires "$exp"
  rec="$(umask 077; mktemp)"
  jq -n --arg e "$(session_get "$key" owner)" --arg ip "$ip" --argjson x "$exp" '{owner_email: $e, ip: $ip, ssh: true, expires: $x}' > "$rec"
  if ! _retry gcloud storage cp -q "$rec" "$(_session_desktop_uri "$key")" >/dev/null 2>&1; then
    rm -f "$rec"; agent_stop "$name" >&2 || true; _devbox_fail "$key" "could not publish the connection"; return 1
  fi
  rm -f "$rec"
  # Stopped while it booted: take it down instead of going active.
  if [ "$(session_get "$key" state)" != starting ]; then _session_desktop_close "$key"; agent_stop "$name" >&2 || true; return 0; fi
  session_set "$key" state active booted_at "$(date +%s)"
  [ "${PIPE_NO_STACK:-}" = 1 ] || agent_prewarm_stack "$name" || echo "WARN: the stack did not start; run fxa-start in the sandbox" >&2
  echo "${key} is up"
}

# devbox_sweep <key>   From session_idle_sweep: stop one that nobody uses, or that is past its limit. In use: an ssh
# login of the agent user (the person's), or work that keeps the 15-minute load at 1 or more, such as a long test.
devbox_sweep() {
  local key="$1" now last why="" use; now="$(date +%s)"
  [ "$(session_get "$key" state)" = active ] || {
    # A boot whose process died: a boot takes minutes.
    [ "$(session_get "$key" state)" = starting ] && [ $(( now - $(jq -r '.created | floor' "$(_session_file "$key")") )) -ge 3600 ] || return 0
    why="the start did not finish"; }
  last="$(jq -r '.last_activity // 0 | tonumber? // 0 | floor' "$(_session_file "$key")")"
  if [ -z "$why" ] && [ "$now" -ge "$(session_get "$key" expires)" ]; then why="time limit"; fi
  if [ -z "$why" ]; then
    [ $(( now - last )) -ge 300 ] || return 0
    # No answer is not "idle": the next sweep asks again.
    use="$(vm_exec "$(worktree_branch_for "$key")" bash -c 'pgrep -u agent "^sshd" >/dev/null || awk "{ exit !(\$3 >= 1) }" /proc/loadavg && echo busy || echo idle' 2>/dev/null | tail -1)" || true
    [ "$use" != busy ] || { session_set "$key" last_activity now; return 0; }
    [ "$use" = idle ] && [ $(( now - last )) -ge "$FXA_DEVBOX_IDLE_SECONDS" ] || return 0
    why=idle
  fi
  _session_lock "$key" || return 0
  if session_stop "$key" "$why" >/dev/null; then session_set "$key" why "$why"; echo "stopped ${key}"; else echo "stop-failed ${key}" >&2; fi
  _session_unlock "$key"
}
