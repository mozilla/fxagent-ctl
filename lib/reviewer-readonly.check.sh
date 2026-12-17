#!/usr/bin/env bash
# reviewer-readonly.check.sh: the fxa-reviewer subagent has no tool that edits, and no Skill tool (a forked skill gets every tool).
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fail=0; check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2] got [$3]"; fail=1; fi; }
tools="$(sed -n 's/^tools: *//p' "$root/agents/fxa-reviewer.md")"
check "the reviewer's tools are read and search only" "Read, Grep, Glob, Bash" "$tools"
check "the reviewer treats the simplify skills as checklists" "1" "$(grep -c 'checklists here: report what they would change' "$root/agents/fxa-reviewer.md")"
exit "$fail"
