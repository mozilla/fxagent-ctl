#!/usr/bin/env bash
# Offline check of a team record's setup recipe: the schema, the PIPE_SETUP_* values, and the root boot
# script the host builds from them (tools by name from tools/, the team's commands as data).
#   bash lib/team-setup.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
py() { python3 -I "$root/lib/team_record.py" "$@"; }
rec() { jq -n --argjson s "$1" '{schema: 1, name: "pyteam", repos: [{slug: "example/py", role: "work"}], prompts: {goal_md: "Run the tests."}, setup: $s}' > "$tmp/r.json"; echo "$tmp/r.json"; }
GOOD='{"tools": ["uv", "rust"], "install": "uv sync --frozen", "services": {"up": "make up", "down": "make down"},
  "run": {"command": "uv run app", "health": "http://localhost:8000/__heartbeat__"}, "verify": {"quality": "make lint && echo \"ok\"", "unit": "make test"}}'

check "a setup with tools from tools/ and one-line commands is valid" "0" "$(py validate "$(rec "$GOOD")" pyteam >/dev/null 2>&1; echo $?)"
check "a tool that is not in tools/ is refused" "1" "$(py validate "$(rec '{"tools": ["curl-pipe-sh"]}')" pyteam 2>&1 | grep -c "is not in tools/")"
check "a command with a newline, or over 200 characters, is refused" "1|1" \
  "$(py validate "$(rec '{"install": "a\nb"}')" pyteam 2>&1 | grep -c 'setup.install must be one line')|$(py validate "$(rec "{\"verify\": {\"unit\": \"$(printf 'x%.0s' $(seq 201))\"}}")" pyteam 2>&1 | grep -c 'setup.verify.unit must be one line')"
check "a health URL that is not on localhost is refused" "1" "$(py validate "$(rec '{"run": {"health": "http://example.com/x"}}')" pyteam 2>&1 | grep -c 'setup.run.health must be')"
check "a team with the FxA stack takes no setup" "1" \
  "$(jq '.stack = {kind: "fxa"} | .repos += [{slug: "mozilla/fxa", role: "dep"}]' "$(rec "$GOOD")" > "$tmp/f.json"; py validate "$tmp/f.json" pyteam 2>&1 | grep -c 'setup is for a team without the FxA stack')"
check "the record gives the loader each command as it is written" 'uv rust|uv sync --frozen|make lint && echo "ok"|http://localhost:8000/__heartbeat__' \
  "$(py env "$(rec "$GOOD")" pyteam | awk -F'\t' '$1 ~ /^PIPE_SETUP_(TOOLS|INSTALL|QUALITY|HEALTH)$/ { v[$1] = $2 } END { print v["PIPE_SETUP_TOOLS"] "|" v["PIPE_SETUP_INSTALL"] "|" v["PIPE_SETUP_QUALITY"] "|" v["PIPE_SETUP_HEALTH"] }')"
check "setup is a platform key: a team admin's setup waits in pending" "null|uv sync --frozen" \
  "$(jq '.people = [{email: "ann@example.com", slack: "U0ANN00001", admin: true}]' "$(rec "$GOOD")" > "$tmp/n.json"; jq 'del(.setup)' "$tmp/n.json" > "$tmp/o.json"; py hold "$tmp/n.json" "$tmp/o.json" | jq -r '(.setup | tostring) + "|" + .pending.setup.install')"

# The fields a folder team had and a record did not.
more() { jq -n --argjson j "$1" --argjson r "$2" --argjson c "$3" '{schema: 1, name: "pyteam", repos: [{slug: "example/py", role: "work"}], prompts: {goal_md: "Run the tests."}, jira: ({project: "PY"} + $j), runner: $r, caps: $c}' > "$tmp/m.json"; echo "$tmp/m.json"; }
check "a record sets the Jira site, the sprint field, the agent runtime and the cap for one run" "https://example.atlassian.net|customfield_10042|codex|12" \
  "$(py env "$(more '{"site": "https://example.atlassian.net", "sprint_field": "customfield_10042"}' '{"runtime": "codex"}' '{"usd_per_run": 12}')" pyteam | awk -F'\t' '{ v[$1] = $2 } END { print v["PIPE_JIRA_SITE"] "|" v["PIPE_JIRA_SPRINT_FIELD"] "|" v["PIPE_AGENT_RUNTIME"] "|" v["PIPE_TEAM_USD_RUN"] }')"
check "a Jira site that is not an Atlassian cloud site, a bad sprint field and an unknown runtime are refused" "1|1|1" \
  "$(py validate "$(more '{"site": "https://jira.example.com"}' '{}' '{}')" pyteam 2>&1 | grep -c 'jira.site must be')|$(py validate "$(more '{"sprint_field": "sprint"}' '{}' '{}')" pyteam 2>&1 | grep -c 'jira.sprint_field must be')|$(py validate "$(more '{}' '{"runtime": "gpt"}' '{}')" pyteam 2>&1 | grep -c 'runner.runtime must be')"
check "a team's cap for one run stays at or below the host's" "1|0" \
  "$(FXA_LLM_RUN_CAP_USD=50 py validate "$(more '{}' '{}' '{"usd_per_run": 51}')" pyteam 2>&1 | grep -c 'caps.usd_per_run must be')|$(FXA_LLM_RUN_CAP_USD=50 py validate "$(more '{}' '{}' '{"usd_per_run": 50}')" pyteam 2>&1 | grep -c 'usd_per_run')"
check "the Jira site is a platform key, and the sprint field is the team's" "null|customfield_10042|https://example.atlassian.net" \
  "$(jq '.people = [{email: "ann@example.com", slack: "U0ANN00001", admin: true}]' "$(more '{"site": "https://example.atlassian.net", "sprint_field": "customfield_10042"}' '{}' '{}')" > "$tmp/n.json"; jq 'del(.jira.site, .jira.sprint_field)' "$tmp/n.json" > "$tmp/o.json"; py hold "$tmp/n.json" "$tmp/o.json" | jq -r '(.jira.site | tostring) + "|" + .jira.sprint_field + "|" + .pending.jira.site')"
# The proxy token of a run takes the team's cap.
check "a run's token takes the team's cap for one run, else the host's" "12|50" \
  "$(for c in 12 ""; do ( FXA_LLM_PROXY_DIR="$tmp/px$c"; PIPE_PROFILE=pyteam PIPE_TEAM_USD_RUN="$c"; [ -n "$c" ] || unset PIPE_TEAM_USD_RUN; unset FXA_LLM_RUN_CAP_USD _FXA_LLM_TOKEN_LOADED; source "$root/lib/llm-token.sh"; t="$(llm_token_for run1)"; jq -r .cap_usd "$FXA_LLM_PROXY_DIR/tokens/$t.json" ); done | tr '\n' '|' | sed 's/|$//')"

# The boot script: built on the host, run as root on the runner.
SANDBOX_ROOT="$root"
eval "$(sed -n '/^_setup_boot_script() {/,/^}/p; /^_setup_has() {/,/^}/p' "$root/lib/agent.sh")"
PIPE_WORKSPACE=/home/agent/py PIPE_SETUP_TOOLS="uv rust" PIPE_SETUP_INSTALL='uv sync --frozen' PIPE_SETUP_QUALITY='make lint && echo "ok"; echo $HOME'
_setup_boot_script > "$tmp/boot.sh"
check "the boot script is valid bash, and a team with a setup has a boot" "0|0" "$(bash -n "$tmp/boot.sh"; echo $?)|$(_setup_has; echo $?)"
file() { sed -n "s#^echo \([A-Za-z0-9+/=]*\) | base64 -d > \"\$D/$1\"\$#\1#p" "$tmp/boot.sh" | base64 -d; }
check "each command reaches the runner as data, quotes and all" 'uv sync --frozen|make lint && echo "ok"; echo $HOME' "$(file install)|$(file quality)"
check "each tool is the script of tools/, in the record's order" "uv rust|$(shasum -a 256 < "$root/tools/rust.sh" | cut -d' ' -f1)" \
  "$(sed -n 's/^echo "$(date -u +%T) tool \([a-z0-9-]*\)".*/\1/p' "$tmp/boot.sh" | tr '\n' ' ' | sed 's/ $//')|$(sed -n 's/^echo "$(date -u +%T) tool rust"; echo \([A-Za-z0-9+\/=]*\) | base64 -d | bash.*/\1/p' "$tmp/boot.sh" | base64 -d | shasum -a 256 | cut -d' ' -f1)"
check "the install runs as agent, never as root" "1|0" "$(grep -c 'sudo -u agent -H bash -c "cd $SETUP_REPO' "$tmp/boot.sh")|$(grep -c 'uv sync' "$tmp/boot.sh")"
check "a tool name that is not a file of tools/ stops the build of the script" "1" "$(PIPE_SETUP_TOOLS='uv ../x' _setup_boot_script 2>&1 >/dev/null | grep -c 'no tool')"
check "a workspace that is not a plain path stops it too" "1" "$(PIPE_WORKSPACE='/home/agent/x; id' _setup_boot_script 2>&1 >/dev/null | grep -c 'not a plain path')"
unset PIPE_SETUP_TOOLS PIPE_SETUP_INSTALL PIPE_SETUP_QUALITY
check "a team with no setup has no setup boot" "1" "$(_setup_has; echo $?)"

[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
