#!/usr/bin/env bash
# Offline check of the skill store: put, versions, revert, remove, the refusals, and what a runner takes.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$tmp"' EXIT
export SANDBOX_ROOT="$here/.." FXA_SKILLS_URI="" FXA_SKILLS_DIR="$tmp/store" CLAUDE_HOME_DIR="$tmp/home" FXA_TEAM_ACTOR="t@example.com"
_teams_actor() { printf '%s' "$FXA_TEAM_ACTOR"; }
aud="$tmp/audit"   # not $tmp in the stub: the store's functions have a local of that name
_teams_audit_note() { echo "$1|$2|$3" >> "$aud"; }
_retry() { "$@"; }
source "$here/skills.sh"

mk() { mkdir -p "$tmp/$1"; printf -- '---\nname: %s\ndescription: Use for the check.\n---\n%s\n' "$2" "$3" > "$tmp/$1/SKILL.md"; }
mk a team-check "one"; printf '#!/usr/bin/env bash\necho hi\n' > "$tmp/a/run.sh"; chmod +x "$tmp/a/run.sh"
out="$(skills_put merino team-check "$tmp/a" "first")"; v1="$(skills_list merino | cut -f3)"
check "put stores a version and makes it live" "skill merino/team-check is at version $v1|merino	team-check	$v1" "$out|$(skills_list)"
check "the live files are in the cache, and a script keeps its exec bit" "one|x" \
  "$(sed -n 5p "$FXA_SKILLS_DIR/merino/skills/team-check/SKILL.md")|$([ -x "$FXA_SKILLS_DIR/merino/skills/team-check/run.sh" ] && echo x)"
skills_put merino team-check "$tmp/a" >/dev/null
check "the same files give the same version" "$v1" "$(skills_list merino | cut -f3)"
mk a team-check "two"; skills_put merino team-check "$tmp/a" "second" >/dev/null; v2="$(skills_list merino | cut -f3)"
check "an edit gives a new version, and the history has the actor and the reason" "1|t@example.com	second" \
  "$([ "$v1" != "$v2" ] && echo 1)|$(skills_history merino team-check | sed -n 1p | cut -f4,5)"
skills_revert merino team-check "$v1" >/dev/null
check "revert makes the old version live" "$v1|one" "$(skills_list merino | cut -f3)|$(sed -n 5p "$FXA_SKILLS_DIR/merino/skills/team-check/SKILL.md")"
check "revert refuses a version that was never stored" "1" "$(skills_revert merino team-check 000000000000 2>/dev/null; echo $?)"
skills_get merino team-check "$tmp/got"
check "get copies the live files, without the version mark" "SKILL.md run.sh" "$(LC_ALL=C ls -A "$tmp/got" | tr '\n' ' ' | sed 's/ $//')"
check "each change wrote an audit row" "4" "$(grep -c '^skill|merino|team-check@' "$tmp/audit")"

# What a runner takes: the team's version, else the platform's, else nothing.
mk p shared-check "platform"; skills_put _platform shared-check "$tmp/p" >/dev/null
check "a runner takes the team's skill, the platform's skill, and no skill of another team" "$FXA_SKILLS_DIR/merino|$FXA_SKILLS_DIR/_platform|1" \
  "$(skills_dir merino team-check)|$(skills_dir merino shared-check)|$(skills_dir relay team-check >/dev/null; echo $?)"
_vm_repo_dirs() { :; }
eval "$(sed -n '/^_vm_skill_allowlist() {/,/^}/p' "$here/agent.sh")"
check "the team's store skills are on its runners' list, and on no other team's" "1|0" \
  "$(PIPE_PROFILE=merino _vm_skill_allowlist | grep -cx team-check)|$(PIPE_PROFILE=relay _vm_skill_allowlist | grep -cx team-check)"

# Refusals.
mk s shared-check "x"; mkdir -p "$tmp/home/skills/humanizer"; mk h humanizer "x"; mk g fxa-stack "x"; mk ho fxa-vm-handoff "x"
check "a team cannot take the name of a platform, host or git skill" "1|1|1" \
  "$(skills_put merino shared-check "$tmp/s" 2>/dev/null; echo $?)|$(skills_put merino humanizer "$tmp/h" 2>/dev/null; echo $?)|$(skills_put merino fxa-stack "$tmp/g" 2>/dev/null; echo $?)"
check "a skill whose script the host runs changes only in git" "1" "$(skills_put _platform fxa-vm-handoff "$tmp/ho" 2>/dev/null; echo $?)"
mk b1 bad-one "x"; printf 'if then\n' > "$tmp/b1/x.sh"
mk b2 bad-two "x"; ln -s /etc/hosts "$tmp/b2/hosts"
mk b3 bad-three "x"; mkdir -p "$tmp/b3/a/b"; echo x > "$tmp/b3/a/b/c"
mk b4 other-name "x"
check "put refuses a bad script, a link, a deep folder, a wrong name and a bad scope" "1|1|1|1|1" \
  "$(skills_put merino bad-one "$tmp/b1" 2>/dev/null; echo $?)|$(skills_put merino bad-two "$tmp/b2" 2>/dev/null; echo $?)|$(skills_put merino bad-three "$tmp/b3" 2>/dev/null; echo $?)|$(skills_put merino bad-four "$tmp/b4" 2>/dev/null; echo $?)|$(skills_put ../x bad-one "$tmp/b1" 2>/dev/null; echo $?)"
# An archive from the store is not trusted: a member that leaves the folder stops the unpack.
python3 - "$tmp/evil.tgz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    i = tarfile.TarInfo("../evil"); i.size = 1; t.addfile(i, io.BytesIO(b"x"))
PY
check "unpack refuses a member that leaves the folder" "1|0" "$(python3 -I "$here/skill_store.py" unpack "$tmp/evil.tgz" "$tmp/u/d" >/dev/null 2>&1; echo $?)|$(ls "$tmp/u" 2>/dev/null | grep -c evil)"

# The dashboard's JSON: where each skill is kept, and one skill's files with their text.
mkdir -p "$tmp/home"; PIPE_PROFILE=merino
j="$(skills_team_json)"
check "the team's skills JSON has a store skill with its version, and a git skill with none" "team|$v1|Use for the check.|2 git|" \
  "$(jq -r '.[] | select(.name == "team-check") | [.source, .version, .description, (.files | length | tostring)] | join("|")' <<< "$j") $(jq -r '.[] | select(.name == "fxa-end") | [.source, .version] | join("|")' <<< "$j")"
check "show gives a file's text and its exec bit, and refuses a skill the team does not get" "one|true|1" \
  "$(skills_show_json team-check | jq -r '.[] | select(.path == "SKILL.md") | .text' | sed -n 5p)|$(skills_show_json team-check | jq -r '.[] | select(.path == "run.sh") | .exec')|$(skills_show_json nope >/dev/null 2>&1; echo $?)"
# A page's save: files change on the live version, a stale base is refused with 2, and a bad script is refused.
R="$tmp/rec.json"
rec() { jq -n --arg b "$1" --arg p "$2" --arg t "$3" '{base: $b, reason: "from the page", files: [{path: $p, text: $t}]}' > "$R"; }
rec "$v1" notes.md "a note"; skills_save merino team-check "$R" >/dev/null
v3="$(skills_list merino | cut -f3)"
check "a save adds a file to the live version, keeps the others, and records the reason" "a note|x|from the page" \
  "$(cat "$FXA_SKILLS_DIR/merino/skills/team-check/notes.md")|$([ -x "$FXA_SKILLS_DIR/merino/skills/team-check/run.sh" ] && echo x)|$(skills_history merino team-check | sed -n 1p | cut -f5)"
rec "$v1" notes.md x; skills_save merino team-check "$R" 2>/dev/null; r1=$?
rec "$v3" run.sh "if then"; skills_save merino team-check "$R" 2>/dev/null; r2=$?
rec "$v3" ../../x.md x; skills_save merino team-check "$R" 2>/dev/null; r3=$?
rec "$v3" tool.bin x; skills_save merino team-check "$R" 2>/dev/null; r5=$?
check "a save from a stale base is refused with 2; a script with a syntax error, a path outside and an unknown file type are refused" "2|1|1|1|$v3" "$r1|$r2|$r3|$r5|$(skills_list merino | cut -f3)"
rec "$v3" new.sh "echo new"; skills_save merino team-check "$R" >/dev/null
jq -n --arg b "$(skills_list merino | cut -f3)" '{base: $b, remove: ["notes.md"]}' > "$R"; skills_save merino team-check "$R" >/dev/null
check "a save adds a script that can run, changes none of the others, and a save removes a file" "new|hi|0" \
  "$(bash "$FXA_SKILLS_DIR/merino/skills/team-check/new.sh" 2>&1; [ -x "$FXA_SKILLS_DIR/merino/skills/team-check/new.sh" ] || echo no-x)|$(bash "$FXA_SKILLS_DIR/merino/skills/team-check/run.sh")|$(ls "$FXA_SKILLS_DIR/merino/skills/team-check" | grep -c notes.md)"
rec "" SKILL.md "$(printf -- '---\nname: new-check\ndescription: Use for the check.\n---\nbody')"; skills_save merino new-check "$R" >/dev/null
check "a save makes a new team skill" "new-check" "$(skills_list merino | cut -f2 | grep -x new-check)"
# A skill of every team: the first save starts from the git copy; only a platform admin saves; a new name is refused.
rec "" notes.md "for all teams"; skills_save _platform fxa-end "$R" >/dev/null
rec "" SKILL.md x; skills_save _platform never-in-git "$R" 2>/dev/null; r4=$?
rec "$(skills_list _platform | awk '$2 == "fxa-end" { print $3 }')" notes.md "by a team admin"; FXA_TEAM_ROLE=team skills_save _platform fxa-end "$R" 2>/dev/null; r6=$?
check "a platform save keeps the git files and adds the change; a new platform name and a team admin are refused" "1|for all teams|1|1" \
  "$(diff -q "$here/../skills/fxa-end/SKILL.md" "$FXA_SKILLS_DIR/_platform/skills/fxa-end/SKILL.md" >/dev/null && echo 1)|$(cat "$FXA_SKILLS_DIR/_platform/skills/fxa-end/notes.md")|$r4|$r6"
check "each team's runners then take the platform version, and the page's list says so; a git-only skill is marked" "$FXA_SKILLS_DIR/_platform|platform|git-only" \
  "$(skills_dir relay fxa-end)|$(skills_team_rows | awk -F'\t' '$1 == "fxa-end" { print $2 }')|$(skills_team_rows | awk -F'\t' '$1 == "fxa-vm-handoff" { print $2 }')"
skills_rm _platform fxa-end >/dev/null
check "with the platform version removed, runners take the git copy again" "1|git" "$(skills_dir relay fxa-end >/dev/null; echo $?)|$(skills_team_rows | awk -F'\t' '$1 == "fxa-end" { print $2 }')"
skills_rm merino new-check >/dev/null; skills_revert merino team-check "$v1" >/dev/null
unset PIPE_PROFILE

skills_rm merino team-check >/dev/null
check "rm leaves no live version, and keeps the history" "|1|9" "$(skills_list merino)|$(skills_dir merino team-check >/dev/null; echo $?)|$(skills_history merino team-check | grep -c .)"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
