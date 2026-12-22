#!/usr/bin/env bash
# The skill store: a skill that a person edits outside git, kept as versions.
#   <store>/<scope>/<name>/<version>.tgz   one version; the version is the hash of its bytes
#   <store>/<scope>/<name>/meta.json       {live, history: [{version, at, actor, reason}]}
# A scope is a team's name, or _platform for every team. The store is the state bucket, with a
# cache in FXA_SKILLS_DIR; with no bucket, the cache is the store. The cache holds the live version
# unpacked at <scope>/skills/<name>, which is the layout the runner's bundle takes.

FXA_SKILLS_URI="${FXA_SKILLS_URI-${FXA_GCE_PROJECT:+gs://${FXA_GCE_PROJECT}-fxa-ai-fixme/skills}}"
FXA_SKILLS_DIR="${FXA_SKILLS_DIR:-${HOME}/.claude/state/skills}"
# Skills with a script that the host itself runs: they change only in git.
FXA_SKILLS_GIT_ONLY="${FXA_SKILLS_GIT_ONLY-fxa-vm-handoff}"
_SKILLS_PY() { python3 -I "${SANDBOX_ROOT}/lib/skill_store.py" "$@"; }

# _skills_ok <scope> <name>   The two names are safe as path parts.
_skills_ok() {
  [[ "$1" =~ ^(_platform|[a-z][a-z0-9-]{1,30})$ ]] && [[ "$2" =~ ^[a-z][a-z0-9-]{1,40}$ ]] \
    || { echo "ERROR: skill ${1:-?}/${2:-?}: the scope is a team name or _platform, and the name has lower-case letters, digits and -" >&2; return 1; }
}

# _skills_meta <scope> <name>   The cached meta.json, or an empty one.
_skills_meta() { cat "${FXA_SKILLS_DIR}/$1/$2.meta.json" 2>/dev/null || echo '{"live":"","history":[]}'; }

# _skills_tgz <scope> <name> <version> <out>   One version's archive, from the cache or the store.
_skills_tgz() {
  local c="${FXA_SKILLS_DIR}/$1/.versions/$2/$3.tgz"
  if [ ! -s "$c" ] && [ -n "$FXA_SKILLS_URI" ]; then
    mkdir -p "$(dirname "$c")"
    gcloud storage cp -q "${FXA_SKILLS_URI}/$1/$2/$3.tgz" "$c.$$" 2>/dev/null && mv -f "$c.$$" "$c" || { rm -f "$c.$$"; return 1; }
  fi
  [ -s "$c" ] && cp "$c" "$4"
}

# _skills_live <scope> <name> <meta file>   Make the cache match a meta.json: its live version unpacked, or no folder.
_skills_live() {
  local scope="$1" name="$2" meta="$3" v dir tmp
  dir="${FXA_SKILLS_DIR}/${scope}/skills/${name}"; mkdir -p "${FXA_SKILLS_DIR}/${scope}/skills"
  v="$(jq -r '.live // ""' "$meta")"
  if [ -n "$v" ] && [ "$(cat "${dir}/.version" 2>/dev/null)" != "$v" ]; then
    tmp="$(mktemp -d "${FXA_SKILLS_DIR}/${scope}/.new.XXXXXX")" || return 1
    _skills_tgz "$scope" "$name" "$v" "${tmp}/v.tgz" && _SKILLS_PY unpack "${tmp}/v.tgz" "${tmp}/d" && printf '%s\n' "$v" > "${tmp}/d/.version" \
      || { rm -rf "$tmp"; echo "ERROR: could not read version ${v} of skill ${scope}/${name}" >&2; return 1; }
    rm -rf "$dir" && mv "${tmp}/d" "$dir"; rm -rf "$tmp"
  elif [ -z "$v" ]; then rm -rf "$dir"; fi
  cp "$meta" "${FXA_SKILLS_DIR}/${scope}/${name}.meta.json.$$" && mv -f "${FXA_SKILLS_DIR}/${scope}/${name}.meta.json.$$" "${FXA_SKILLS_DIR}/${scope}/${name}.meta.json"
}

# _skills_commit <scope> <name> <live version> <reason>   Add a history row, set the live version, and write
# the meta.json: to the store only when no one else wrote since this host read it, then to the cache.
_skills_commit() {
  local scope="$1" name="$2" v="$3" why="$4" new gen=0 out
  [ "$scope" != _platform ] || [ "${FXA_TEAM_ROLE:-platform}" = platform ] || { echo "ERROR: only a platform admin changes a skill of every team" >&2; return 1; }
  new="$(mktemp "${TMPDIR:-/tmp}/fxa-skill.XXXXXX")" || return 1
  if [ -n "$FXA_SKILLS_URI" ]; then
    gen="$(gcloud storage objects describe "${FXA_SKILLS_URI}/${scope}/${name}/meta.json" --format='value(generation)' 2>/dev/null)"; [[ "$gen" =~ ^[0-9]+$ ]] || gen=0
    [ "$gen" = 0 ] || gcloud storage cat "${FXA_SKILLS_URI}/${scope}/${name}/meta.json#${gen}" > "${FXA_SKILLS_DIR}/${scope}/${name}.meta.json" 2>/dev/null \
      || { rm -f "$new"; echo "ERROR: could not read skill ${scope}/${name} from the store" >&2; return 1; }
  fi
  _skills_meta "$scope" "$name" | jq --arg v "$v" --arg a "$(_teams_actor)" --arg r "$why" --arg t "$(date -u +%FT%TZ)" \
    '.live = $v | .history = ((.history // []) + [{version: $v, at: $t, actor: $a, reason: $r}])[-200:]' > "$new" || { rm -f "$new"; return 1; }
  if [ -n "$FXA_SKILLS_URI" ] && ! out="$(gcloud storage cp -q "$new" "${FXA_SKILLS_URI}/${scope}/${name}/meta.json" --if-generation-match="$gen" 2>&1)"; then
    rm -f "$new"
    grep -qiE 'precondition|412' <<< "$out" && { echo "ERROR: skill ${scope}/${name} changed in the store; run skill sync and try again" >&2; return 2; }
    echo "ERROR: could not write skill ${scope}/${name}: $(tail -1 <<< "$out")" >&2; return 1
  fi
  _skills_live "$scope" "$name" "$new"; local rc=$?; rm -f "$new"
  _teams_audit_note "skill" "$scope" "${name}@${v:-removed}${why:+: ${why}}"
  return $rc
}

# skills_put <scope> <name> <dir> [<reason>]   Check a folder, store it as a version, and make it live.
skills_put() {
  local scope="$1" name="$2" dir="$3" why="${4:-}" tmp v other
  _skills_ok "$scope" "$name" || return 1
  case " $FXA_SKILLS_GIT_ONLY " in *" $name "*) echo "ERROR: skill ${name} changes only in git: the host runs its scripts" >&2; return 1 ;; esac
  if [ "$scope" != _platform ]; then
    # A team's skill must not take the place of one that every team gets.
    for other in "${FXA_SKILLS_DIR}/_platform/skills/${name}" "${SANDBOX_ROOT}/skills/${name}" "${CLAUDE_HOME_DIR:-$HOME/.claude}/skills/${name}"; do
      [ ! -e "$other" ] || { echo "ERROR: ${name} is a skill of every team; give the team's copy a new name" >&2; return 1; }
    done
  fi
  _SKILLS_PY check "$dir" "$name" || return 1
  mkdir -p "${FXA_SKILLS_DIR}/${scope}/.versions/${name}"
  tmp="$(mktemp "${TMPDIR:-/tmp}/fxa-skill.XXXXXX")" || return 1
  v="$(_SKILLS_PY pack "$dir" "$tmp")" && [ -n "$v" ] || { rm -f "$tmp"; return 1; }
  # A version's name is the hash of its bytes: a second write of it changes nothing.
  if [ -n "$FXA_SKILLS_URI" ]; then
    _retry gcloud storage cp -q "$tmp" "${FXA_SKILLS_URI}/${scope}/${name}/${v}.tgz" >/dev/null 2>&1 \
      || { rm -f "$tmp"; echo "ERROR: could not write version ${v} of skill ${scope}/${name}" >&2; return 1; }
  fi
  mv -f "$tmp" "${FXA_SKILLS_DIR}/${scope}/.versions/${name}/${v}.tgz"
  _skills_commit "$scope" "$name" "$v" "$why" && echo "skill ${scope}/${name} is at version ${v}"
}

# skills_revert <scope> <name> <version>   Make an earlier version live again.
skills_revert() {
  _skills_ok "$1" "$2" || return 1
  _skills_meta "$1" "$2" | jq -e --arg v "$3" '.history | any(.version == $v and $v != "")' >/dev/null \
    || { echo "ERROR: skill $1/$2 has no version ${3:-?}; see skill history $1 $2" >&2; return 1; }
  _skills_commit "$1" "$2" "$3" "revert" && echo "skill $1/$2 is at version $3"
}

# skills_rm <scope> <name>   No live version: runners get the git copy again, or no skill. The history stays.
skills_rm() {
  _skills_ok "$1" "$2" || return 1
  [ -n "$(_skills_meta "$1" "$2" | jq -r '.live // ""')" ] || { echo "ERROR: skill $1/$2 has no live version" >&2; return 1; }
  _skills_commit "$1" "$2" "" "removed" && echo "skill $1/$2 has no live version"
}

# skills_get <scope> <name> <dir>   Copy the live version's files to a folder.
skills_get() {
  _skills_ok "$1" "$2" || return 1
  [ -d "${FXA_SKILLS_DIR}/$1/skills/$2" ] || { echo "ERROR: skill $1/$2 has no live version in the store" >&2; return 1; }
  mkdir -p "$3" && cp -R "${FXA_SKILLS_DIR}/$1/skills/$2/." "$3/" && rm -f "$3/.version"
}

# skills_history <scope> <name>   Newest first: version, time, actor, reason.
skills_history() {
  _skills_ok "$1" "$2" || return 1
  _skills_meta "$1" "$2" | jq -r '.live as $l | .history | reverse[] | [(if .version == $l and .version != "" then "*" else " " end), (if .version == "" then "(removed)" else .version end), .at, .actor, .reason] | @tsv'
}

# skills_list [<scope>]   Each skill with a live version: scope, name, version.
skills_list() {
  local f s n v
  for f in "${FXA_SKILLS_DIR}"/${1:-*}/*.meta.json; do
    [ -f "$f" ] || continue
    v="$(jq -r '.live // ""' "$f")"; [ -n "$v" ] || continue
    n="$(basename "$f" .meta.json)"; s="$(basename "$(dirname "$f")")"
    printf '%s\t%s\t%s\n' "$s" "$n" "$v"
  done
}

# skills_scope_names <scope>   The names with a live version in a scope, one a line.
skills_scope_names() { skills_list "$1" | cut -f2; }

# skills_dir <team> <name>   Where the runner's bundle takes a skill from the store: the team's version, else
# the platform's. Prints the folder that holds skills/<name>; fails when the store has no live version.
skills_dir() {
  local s
  for s in "$1" _platform; do
    [ -n "$s" ] && [ -f "${FXA_SKILLS_DIR}/${s}/skills/$2/SKILL.md" ] && { printf '%s\n' "${FXA_SKILLS_DIR}/${s}"; return 0; }
  done
  return 1
}

# skills_team_rows   For the loaded team: each skill its runners get, as name<TAB>source<TAB>version<TAB>folder.
# The source is team or platform (the skill store) or git. A repo's own .claude/skills are not here.
skills_team_rows() {
  local s sd d src="" team="${PIPE_PROFILE:-}" home="${CLAUDE_HOME_DIR:-$HOME/.claude}" seen=" "
  for s in $(_vm_skill_allowlist) $( [ -z "$team" ] || ls "${SANDBOX_ROOT}/profiles/${team}/skills" 2>/dev/null ); do
    case "$seen" in *" $s "*) continue ;; esac; seen="${seen}${s} "
    if sd="$(skills_dir "$team" "$s")"; then
      printf '%s\t%s\t%s\t%s\n' "$s" "$([ "$sd" = "${FXA_SKILLS_DIR}/_platform" ] && echo platform || echo team)" "$(cat "${sd}/skills/${s}/.version" 2>/dev/null)" "${sd}/skills/${s}"
      continue
    fi
    for d in "${home}/skills/${s}" "${SANDBOX_ROOT}/skills/${s}"; do
      # git-only: the host runs its scripts, so no page changes it.
      src=git; case " $FXA_SKILLS_GIT_ONLY " in *" $s "*) src=git-only ;; esac
      [ -f "${d}/SKILL.md" ] && { printf '%s\t%s\t\t%s\n' "$s" "$src" "$d"; continue 2; }
    done
    # team-git: the team's own copy in git, which a save here replaces.
    d="${SANDBOX_ROOT}/profiles/${team:-_}/skills/${s}"
    [ ! -f "${d}/SKILL.md" ] || printf '%s\tteam-git\t\t%s\n' "$s" "$d"
  done
}

# skills_team_json   The loaded team's skills for the dashboard.
skills_team_json() { skills_team_rows | _SKILLS_PY describe; }

# skills_show_json <name>   One of the loaded team's skills with its files' text.
skills_show_json() {
  local dir
  dir="$(skills_team_rows | awk -F'\t' -v n="$1" '$1 == n && !f { print $4; f = 1 }')"
  [ -n "$dir" ] || { echo "ERROR: this team's runners get no skill ${1:-?}" >&2; return 1; }
  _SKILLS_PY show "$dir"
}

# Which files a page's save can change: text and scripts. A new script can run.
FXA_SKILLS_EDIT_EXT="${FXA_SKILLS_EDIT_EXT-.md .sh .py .json .txt}"

# skills_save <scope> <name> <record.json>   A page's save of a skill: {base, reason, files: [{path, text}],
# remove: [path]}. base is the version the page read ("" for a git copy or a new skill); 2 when it is not live now.
skills_save() {
  local scope="$1" name="$2" rec="$3" live base="" from="" tmp rc=0 d
  _skills_ok "$scope" "$name" || return 1
  # ponytail: the base is checked against this host's cache; run skill sync first if a second host ever writes.
  live="$(_skills_meta "$scope" "$name" | jq -r '.live // ""')"
  base="$(jq -r '.base // ""' "$rec")" || return 1
  [ "$base" = "$live" ] || { echo "ERROR: someone changed this skill since you opened it; load it again" >&2; return 2; }
  # The base files: the live version, else the copy in git, else none (a new team skill).
  if [ -n "$live" ]; then from="${FXA_SKILLS_DIR}/${scope}/skills/${name}"
  elif [ "$scope" = _platform ]; then
    for d in "${SANDBOX_ROOT}/skills/${name}" "${CLAUDE_HOME_DIR:-$HOME/.claude}/skills/${name}"; do
      [ -n "$from" ] || [ ! -f "${d}/SKILL.md" ] || from="$d"
    done
    # A new one would reach no runner: a team's list has only the names that git or its record gives.
    [ -n "$from" ] || { echo "ERROR: ${name} is not a skill of every team; a new one starts in git" >&2; return 1; }
  elif [ -d "${SANDBOX_ROOT}/profiles/${scope}/skills/${name}" ]; then from="${SANDBOX_ROOT}/profiles/${scope}/skills/${name}"; fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/fxa-skill.XXXXXX")" || return 1
  # shellcheck disable=SC2086  # one extension per word
  _SKILLS_PY apply "$from" "$rec" "${tmp}/${name}" $FXA_SKILLS_EDIT_EXT && skills_put "$scope" "$name" "${tmp}/${name}" "$(jq -r '.reason // "" | tostring | .[0:200]' "$rec")" || rc=$?
  rm -rf "$tmp"; return "$rc"
}

# skills_sync   Bring the cache to the store's state: each meta.json and its live version.
skills_sync() {
  [ -n "$FXA_SKILLS_URI" ] || { echo "no skill store (FXA_GCE_PROJECT is unset): the cache is the store"; return 0; }
  local metas m scope name tmp n=0 rc=0
  if ! metas="$(gcloud storage ls "${FXA_SKILLS_URI}/*/*/meta.json" 2>&1)"; then
    grep -qi 'matched no objects' <<< "$metas" || { echo "ERROR: could not list ${FXA_SKILLS_URI}: $(tail -1 <<< "$metas")" >&2; return 1; }
    metas=""
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/fxa-skill.XXXXXX")" || return 1
  for m in $metas; do
    name="$(basename "$(dirname "$m")")"; scope="$(basename "$(dirname "$(dirname "$m")")")"
    _skills_ok "$scope" "$name" 2>/dev/null || continue
    mkdir -p "${FXA_SKILLS_DIR}/${scope}"
    gcloud storage cat "$m" > "$tmp" 2>/dev/null && jq -e '.history' "$tmp" >/dev/null 2>&1 && _skills_live "$scope" "$name" "$tmp" \
      || { echo "WARN: could not fetch skill ${scope}/${name}" >&2; rc=1; continue; }
    n=$((n + 1))
  done
  rm -f "$tmp"; echo "skills: ${n} in the store"; return "$rc"
}
