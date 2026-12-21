#!/bin/bash
# The runtime contract: every runtime file defines the same runtime_* functions,
# and nothing else in the tree may branch on the runtime.

[ -n "${_FXA_RUNTIME_LOADED:-}" ] && return 0
_FXA_RUNTIME_LOADED=claude

runtime_setup_config() { _setup_claude_config "$1"; }

runtime_inject_auth() {
  local workspace_dir="$1" run="${2:-}"
  # With the run name, so a proxy run token needs no raw key in the ctl env. No credential stops the launch.
  _inject_claude_auth "$workspace_dir" "$run" && return 0
  echo "NOTE: Set FXA_LLM_PROXY_URL on the host and run the LLM proxy (infra/llm-proxy/proxy.py):"
  echo "      a runner gets a run token for the proxy, never a key."
  return 1
}

# `claude -p` takes the prompt as an argument, newlines intact. A TUI paste let
# runs idle while they looked healthy; /goal works the same in -p.
# The launch is a script so that $(cat prompt) expands in the VM, not on the host.
# Not stdin: a SessionStart hook consumes it.
# FXA_AGENT_EFFORT must stay fixed for a run: a change invalidates the prompt cache,
# and cache reads are most of a run's cost.
runtime_write_prompt() {
  local prompt="$1" workspace_dir="$2"
  local effort=""
  [ -n "${FXA_AGENT_EFFORT-medium}" ] && effort=" --effort ${FXA_AGENT_EFFORT-medium}"
  local open=""; [ "${FXA_SESSION_MODE:-}" = 1 ] && [ "${FXA_SESSION_OPEN:-}" = 1 ] && open=1
  printf '%s\n' "$prompt" | slot_write "${workspace_dir}/.fxa-auto-prompt.txt"
  local partial="" out="tee -a /workspace/.fxa-auto-claude.jsonl"
  [ "${FXA_SESSION_MODE:-}" = 1 ] && { partial="$_SESSION_CLAUDE_PARTIAL"; out=": > /workspace/.fxa-auto-stream.jsonl; ${_SESSION_CLAUDE_SPLIT}"; }
  # A team stack: each repo's CLAUDE.md, rules, skills and agents load.
  local trees; trees="$({ trees_claude_flags "$(cat "${workspace_dir}/.fxa-trees-untrusted" 2>/dev/null)" < "${workspace_dir}/.fxa-trees.tsv"; } 2>/dev/null || true)"
  if [ -n "$open" ]; then
    # One process for the session: the host appends jq-built lines to the input file. The key
    # moves to a file the helper reads, so it is not in the environment of the agent's tools.
    jq -nc --arg p "$prompt" '{type:"user",uuid:"boot",message:{role:"user",content:$p}}' | slot_write "${workspace_dir}/.fxa-in.jsonl"
    slot_write "${workspace_dir}/.fxa-auto-launch.sh" <<LAUNCH
test -f /workspace/.fxa-auto-token && source /workspace/.fxa-auto-token && rm -f /workspace/.fxa-auto-token
[ -n "\${ANTHROPIC_API_KEY:-}" ] && { ( umask 077; printf '%s\n' "\$ANTHROPIC_API_KEY" > /home/agent/.fxa-key ); unset ANTHROPIC_API_KEY; }
source /etc/agent-env.sh
${_MCP_LAUNCH_SNIPPET}
cd /workspace
${trees:+export CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1}
# An id restarts the process after a crash: resume it. The second argument is the first line to read; without it, only new lines.
if [ -n "\${1:-}" ]; then n=0; [[ "\${2:-}" =~ ^[0-9]+\$ ]] && n="+\$2"; r="--resume \$1"; else n=+1; r="${FXA_CLAUDE_RESUME:+--resume ${FXA_CLAUDE_RESUME}}"; fi
tail -n "\$n" -f /workspace/.fxa-in.jsonl | claude -p --input-format stream-json --replay-user-messages --settings '{"apiKeyHelper":"cat /home/agent/.fxa-key"}' \$r${_CLAUDE_TOOLS_FLAG} --permission-mode bypassPermissions${_MCP_CLAUDE_FLAGS}${trees} \\
  --model ${FXA_AGENT_MODEL:-claude-opus-5-5}${effort} --output-format stream-json --verbose${partial} 2>&1 \\
  | { ${out}; }
LAUNCH
    return 0
  fi
  slot_write "${workspace_dir}/.fxa-auto-launch.sh" <<LAUNCH
test -f /workspace/.fxa-auto-token && source /workspace/.fxa-auto-token && rm -f /workspace/.fxa-auto-token
source /etc/agent-env.sh
${_MCP_LAUNCH_SNIPPET}
cd /workspace
${trees:+export CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1}
claude -p "\$(cat /workspace/.fxa-auto-prompt.txt)"${FXA_CLAUDE_RESUME:+ --resume ${FXA_CLAUDE_RESUME}} --permission-mode bypassPermissions${_CLAUDE_TOOLS_FLAG}${_MCP_CLAUDE_FLAGS}${trees} \\
  --model ${FXA_AGENT_MODEL:-claude-opus-5-6}${effort} --output-format stream-json --verbose${partial} 2>&1 \\
  | { ${out}; }
LAUNCH
}

# Runs inside screen's `bash -c '<cmd>; exec bash'`, so no single quotes here.
# screen stays as the supervisor: attach, tail, and alive are unchanged. The
# JSONL is the durable transcript; screen scrollback dies with the session.
runtime_launch_cmd() { printf '%s' "bash /workspace/.fxa-auto-launch.sh"; }

runtime_submit_prompt() {
  echo "Prompt passed to claude -p at launch; nothing to submit." >&2
  return 0
}

runtime_alive_pattern() { printf '%s' '^claude -p'; }

runtime_prompt_header() {
  local key="$1" summary="$2"
  # A team with no FxA stack has no FxA harness in its repo.
  if [ "${PIPE_NO_STACK:-}" = 1 ]; then
    cat <<HDR
/goal Resolve Jira issue ${key} ("${summary}"). Full ticket context is in
/workspace/.fxa-jira-context.md — read it first. The team's rules and the
operations guide are in your CLAUDE.md.
HDR
    return 0
  fi
  cat <<HDR
/goal Resolve Jira issue ${key} ("${summary}"). Full ticket context is in
/workspace/.fxa-jira-context.md — read it first. Project conventions are in
/workspace/ai/AGENTS.md and in the operations guide in your CLAUDE.md.
HDR
}

runtime_prompt_handoff_step() {
  cat <<'STEP'
9. Write /workspace/.fxa-auto-done.json LAST, with keys {issue, branch, pr_title,
   pr_body, commit_body, media_paths, files}. files: {path: why}; only those ship. pr_title is the scoped conventional commit
   subject (e.g. 'fix(settings): handle cached signin state'); the Jira key goes in
   pr_body, never the title. commit_body: 'Because:', 'This commit:' and
   'Closes <the Jira key>', at most 15 lines. media_paths: paths relative to /workspace, or
   []. This file is your DONE signal: write it only when the working tree holds
   exactly what should ship. Write it to /workspace/.fxa-auto-done.json.tmp, run
   'bash ~/.claude/skills/fxa-vm-handoff/check.sh --fix' and fix what it prints,
   then 'mv' it into place.
STEP
}

runtime_skill_ref() { printf '/%s' "$1"; }

# Claude Code rejects a /goal that is too long. In -p mode the run then ends at
# once with num_turns 0 and no error flag.
runtime_prompt_max_chars() { printf '%s' "${FXA_GOAL_MAX_CHARS:-4000}"; }

# A human attaching to the TUI may need to re-authenticate, so the credential is re-staged.
runtime_attach_hook() {
  local workspace_dir="$1"
  # Only a tart mount carries the re-staged file to the runner; elsewhere it would sit on the host.
  [ "${FXA_VM_BACKEND:-}" = tart ] || return 0
  _inject_claude_auth "$workspace_dir" "${2:-}"
  return 0
}

# The runner side of an append to the input file, shared by send and interrupt. A line goes to a temp file first:
# a cut transfer has no final newline and is refused, so claude never sees half a line.
# The mkdir lock keeps two writers from interleaving; a lock older than a minute is stale and is taken over.
IFS= read -r -d '' _RT_IN_TAKE <<'EOS' || true
    t=/workspace/.fxa-in.$$.tmp; l=/workspace/.fxa-in.lock; h=
    trap 'rm -f "$t"; [ -z "$h" ] || rmdir "$l"' EXIT; trap 'exit 1' TERM INT HUP
    cat > "$t" && [ -s "$t" ] && [ -z "$(tail -c 1 "$t")" ] || exit 1
    i=0; until mkdir "$l" 2>/dev/null; do i=$((i+1)); if [ $i -gt ${FXA_IN_LOCK_TRIES:-50} ]; then [ -n "$(find "$l" -maxdepth 0 -mmin +1 2>/dev/null)" ] || exit 1; rmdir "$l" 2>/dev/null; fi; sleep 0.2; done; h=1
EOS
_RT_IN_PUT='cat "$t" >> /workspace/.fxa-in.jsonl; rc=$?; rmdir "$l"; h=; [ $rc = 0 ] || exit 1'

# runtime_send <key> <message file>: append one user line to the open process; prints "<uuid> <results so far>".
runtime_send() {
  local key="$1" uuid line out s
  uuid="$(_session_uuid)"; [[ "$uuid" =~ $_SESSION_UUID_RE ]] || return 1
  line="$(jq -cn --arg u "$uuid" --rawfile t "$2" '{type:"user",uuid:$u,message:{role:"user",content:$t}}')" || return 1
  [ -n "$line" ] || return 1
  # The runner counts results first, so the caller knows which result is the reply. Empty output means the call failed.
  s="$_RT_IN_TAKE
    n=\$(grep -c \"\\\"type\\\":\\\"result\\\"\" /workspace/.fxa-auto-claude.jsonl 2>/dev/null || true)
    $_RT_IN_PUT
    echo \"\${n:-0}\""
  out="$(printf '%s\n' "$line" | _session_sh_in "$(worktree_branch_for "$key")" 60 100 "$s")" || return 1
  [[ "$out" =~ ^[0-9]+$ ]] || return 1
  jq -cn --arg u "$uuid" --argjson ts "$(date +%s)" '{uuid:$u,ts:$ts}' >> "${SESSION_DIR}/${key}.ledger.jsonl"
  echo "$uuid $out"
}

# runtime_interrupt <key>: append an interrupt control line, then wait up to FXA_INTERRUPT_WAIT s (10) for a result
# that names the running turn. 0 when it came, 1 when not or when the append failed.
runtime_interrupt() {
  local key="$1" u line w="${FXA_INTERRUPT_WAIT:-10}" out s
  u="$(_session_turn_uuid "$key")" || return 1
  [[ "$w" =~ ^[0-9]+$ ]] || w=10
  line="$(jq -cn --arg r "$(openssl rand -hex 4)" '{type:"control_request",request_id:$r,request:{subtype:"interrupt"}}')" || return 1
  [ -n "$line" ] || return 1
  s="$_RT_IN_TAKE
    $_RT_IN_PUT
    for i in \$(seq $(( w * 5 + 1 ))); do
      [ \"\$(grep '\"type\":\"result\"' /workspace/.fxa-auto-claude.jsonl 2>/dev/null | grep -c '\"${u}\"' || true)\" -gt 0 ] && { echo done; exit 0; }
      sleep 0.2
    done
    echo wait"
  out="$(printf '%s\n' "$line" | _session_sh_in "$(worktree_branch_for "$key")" $(( w + 60 )) 100 "$s")" || return 1
  [ "$out" = done ]
}
