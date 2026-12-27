#!/usr/bin/env bash
# Offline check that a team with no FxA stack (PIPE_NO_STACK=1) gets the core guide, a neutral voice and
# neutral wrap-up text, and no FxA-only skill or subagent, and that FxA keeps its own.
#   bash lib/guide-layers.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
SANDBOX_ROOT="$root"; unset PIPE_NO_STACK FXA_ANDROID PIPE_TEAM_SKILLS FXA_SESSION_MODE
_profile_guide_trees() { :; }; profile_file() { :; }; android_overlay() { :; }; _vm_repo_dirs() { :; }
session_get() { echo claude; }; runtime_skill_ref() { printf '/%s' "$1"; }
eval "$(sed -n '/^vm_guide_build() {/,/^}/p; /^_vm_skill_allowlist() {/,/^}/p; /^_vm_agent_files() {/,/^}/p; /^_vm_section_core() {/,/^}/p; /^_setup_has() {/,/^}/p' "$root/lib/agent.sh")"
eval "$(sed -n '/^_session_wrapup_steps() {/,/^}/p' "$root/lib/session.sh")"
voice() { awk -v nostack="${PIPE_NO_STACK:-}" -f "$root/lib/guide-layers.awk" "$root/guide/voice.md"; }

for mode in session pipeline; do
  g="$(PIPE_NO_STACK=1 vm_guide_build "$mode")"
  for term in fxa-start localhost:9000 /fxa-verify /fxa-test-plan fxa-settings 123done 'FxA stack' fxa-jira-link fxa-reviewer mozilla/fxa '~/firefox'; do
    check "$mode, no FxA stack: the guide has no '$term'" "0" "$(grep -cF -- "$term" <<< "$g")"
  done
  check "$mode, no FxA stack: the guide names the team's own verify" "1" "$(grep -c '^use `/team-verify`' <<< "$g")"
  check "$mode, no FxA stack: the shared rules stay" "1|1" "$(grep -c '^## 4. What the host refuses to ship' <<< "$g")|$(grep -c 'Run .rm. in a Bash call of its own' <<< "$g")"
  f="$(vm_guide_build "$mode")"
  check "$mode: both guides say when a passed check stands, and that a bot's finding is a claim" "1 1|1 1" \
    "$(grep -c '^- A check that passed stays valid' <<< "$g") $(grep -c '^- A finding from a subagent' <<< "$g")|$(grep -c '^- A check that passed stays valid' <<< "$f") $(grep -c '^- A finding from a subagent' <<< "$f")"
  check "$mode: only a session gets the rule for a change midway" "$([ "$mode" = session ] && echo '1|1' || echo '0|0')" \
    "$(grep -c '^- When a message changes the request' <<< "$g")|$(grep -c '^- When a message changes the request' <<< "$f")"
  check "$mode: no marker line reaches either guide" "0|0" "$(grep -c 'fxa-stack:\|no-stack:' <<< "$g")|$(grep -c 'fxa-stack:\|no-stack:' <<< "$f")"
  check "$mode: FxA's guide keeps the stack, and has no text for other teams" "1|0" \
    "$(grep -c '^fxa-start  ' <<< "$f" | sed 's/^[1-9][0-9]*$/1/')|$(grep -c "The team's setup\|/team-verify" <<< "$f")"
done

check "FxA's skills have the test plan and the Jira link, and a team with no FxA stack does not" "2|0" \
  "$(_vm_skill_allowlist | grep -cx 'fxa-test-plan\|fxa-jira-link')|$(PIPE_NO_STACK=1 _vm_skill_allowlist | grep -cx 'fxa-test-plan\|fxa-jira-link')"
check "both get the handoff, the end notes and the generic review skills" "5|5" \
  "$(_vm_skill_allowlist | grep -cx 'fxa-vm-handoff\|fxa-end\|quick-review\|ponytail-review\|code-simplifier')|$(PIPE_NO_STACK=1 _vm_skill_allowlist | grep -cx 'fxa-vm-handoff\|fxa-end\|quick-review\|ponytail-review\|code-simplifier')"
check "FxA gets every subagent, and a team with no FxA stack only the explorer" "agents|agents/fxa-explore.md" "$(_vm_agent_files)|$(PIPE_NO_STACK=1 _vm_agent_files)"

check "the voice: FxA's fox, and a neutral voice with no marker" "1|0|0" \
  "$(voice | grep -c 'you are FxAgent')|$(PIPE_NO_STACK=1 voice | grep -c 'FxA\|Mozilla\|fox\|Fluent')|$( { voice; PIPE_NO_STACK=1 voice; } | grep -c '<!--')"
check "the neutral voice keeps the shared lines" "6" "$(PIPE_NO_STACK=1 voice | wc -l | tr -d ' ')"

w="$(PIPE_NO_STACK=1 _session_wrapup_steps agent-x)"
check "wrap-up, no FxA stack: no FxA skill or subagent, the generic review skills" "0|3" \
  "$(grep -c 'fxa-reviewer\|fxa-writer\|fxa-review-quick\|fxa-unslop\|fxa-vm-selfcheck\|/fxa-verify' <<< "$w")|$(grep -o '/quick-review\|/ponytail-review\|/code-simplifier' <<< "$w" | sort -u | wc -l | tr -d ' ')"
check "wrap-up, no FxA stack: the team's verify skill only with a setup recipe" "0|1" \
  "$(grep -c '/team-verify' <<< "$w")|$(PIPE_NO_STACK=1 PIPE_SETUP_UNIT='make test' _session_wrapup_steps agent-x | grep -c 'Verify with /team-verify')"
check "wrap-up, FxA: the review and the write-up stay in the subagents" "1|1|0" \
  "$(_session_wrapup_steps agent-x | grep -c 'fxa-reviewer subagent')|$(_session_wrapup_steps agent-x | grep -c 'fxa-writer subagent')|$(_session_wrapup_steps agent-x | grep -c 'team-verify\|/quick-review')"

check "wrap-up: each kind of session checks a blocker before it fixes it" "1|1|1" \
  "$(_session_wrapup_steps agent-x | grep -c 'Check each blocker against the code')|$(PIPE_NO_STACK=1 _session_wrapup_steps agent-x | grep -c 'Check each blocker against the code')|$(session_get() { echo codex; }; _session_wrapup_steps agent-x | grep -c 'Check each blocker against the code')"

c="$(_vm_section_core)"
check "the core sandbox section has no FxA skill, and keeps the line that the pipeline swaps for the guide" "0|1" \
  "$(grep -c 'fxa-test-plan\|fxa-page-shot\|fxa-storybook\|fxa-functional\|frozen' <<< "$c")|$(grep -c '^First, read `/etc/vm-agent-guide.md`' <<< "$c")"
for rt in claude codex; do
  eval "$(sed -n '/^runtime_prompt_header() {/,/^}/p' "$root/lib/runtime-$rt.sh")"
  check "$rt goal header: FxA's harness only for a team with the FxA stack" "1|0" \
    "$(runtime_prompt_header K-1 t | grep -c 'Project conventions')|$(PIPE_NO_STACK=1 runtime_prompt_header K-1 t | grep -c 'Project conventions')"
  # ai/ is gitignored in FxA, so no runner has it.
  check "$rt goal header: it names no file that the runner lacks" 0 "$(runtime_prompt_header K-1 t | grep -c 'ai/AGENTS.md')"
done

eval "$(sed -n '/^_jira_render_rebase_prompt() {/,/^}/p' "$root/fxa-sandbox-ctl")"; runtime_prompt_handoff_step() { :; }
f="$(_jira_render_rebase_prompt K-1 b t)"; g="$(PIPE_NO_STACK=1 _jira_render_rebase_prompt K-1 b t)"
check "the rebase goal: FxA's test and lint commands only for a team with the FxA stack" "2|0|2" \
  "$(grep -c 'npx nx' <<< "$f")|$(grep -c 'in FxA\|npx nx' <<< "$g")|$(grep -c 'in a Rust repo' <<< "$g")"

# The runner has the hook in ~/.claude/hooks, beside ~/.claude/skills.
h="$(mktemp -d "${TMPDIR:-/tmp}/fxa-guide.XXXXXX")"; trap 'rm -rf "$h"' EXIT
mkdir -p "$h/hooks" "$h/skills"; cp "$root/hooks/fxa-bash-guard.sh" "$h/hooks/"
guard() { echo '{"tool_input": {"command": "sleep 60"}}' | bash "$h/hooks/fxa-bash-guard.sh" 2>&1; echo "rc=$?"; }
g="$(guard)"; mkdir "$h/skills/fxa-stack"; f="$(guard)"
check "the sleep guard blocks every team, and names FxA's waits only beside FxA's stack skill" "0|1|2|1" \
  "$(grep -c 'skills/fxa-' <<< "$g")|$(grep -c 'rc=2' <<< "$g")|$(grep -c 'skills/fxa-' <<< "$f")|$(grep -c 'rc=2' <<< "$f")"

[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
