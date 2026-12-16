#!/usr/bin/env bash
# check.sh <repo dir> [base ref]   The rules for a new DB migration in packages/db-migrations, on the change against
# the base: committed, staged, unstaged and untracked files. Prints each broken rule and exits 1;
# silent and 0 when the change adds no migration or follows the rules.
set -euo pipefail
repo="$1" base="${2:-origin/main}" dbs="packages/db-migrations/databases" bad=0
no() { echo "migration: $*"; bad=1; }
g() { git -C "$repo" "$@"; }
mb="$(g merge-base "$base" HEAD)"
# "<status>\t<path>" for every changed path under the databases, untracked ones as A.
changes="$( { g diff --name-status --no-renames "$mb" -- "$dbs"; g ls-files --others --exclude-standard -- "$dbs" | sed 's/^/A\t/'; } | sort -u)"
[ -n "$changes" ] || exit 0

# _sql <file>   The file with comments removed: /* */ blocks, then -- lines and trailing -- comments.
_sql() { awk '/^[[:space:]]*\/\*/ { b = 1 } b { if ($0 ~ /\*\//) b = 0; next } 1' "$1" | sed -E 's/--.*$//' | grep -v '^[[:space:]]*$' || true; }

while IFS=$'\t' read -r st path; do
  case "$path" in
    "$dbs"/*/patches/*) [ "$st" = A ] || no "${path} is a published patch: add a new patch instead of changing it (status ${st})." ;;
    "$dbs"/*/target-patch.json) [ "$st" = M ] || no "${path}: only its level changes (status ${st})." ;;
    "$dbs"/README.md) ;;
    *) no "${path} is not a patch or a target-patch.json: a new database needs a person." ;;
  esac
done <<< "$changes"

for db in $(sed -nE "s#^[AM]\t${dbs}/([^/]+)/.*#\1#p" <<< "$changes" | sort -u); do
  d="${dbs}/${db}"
  old="$(g show "${base}:${d}/target-patch.json" 2>/dev/null | jq -r .level)" || { no "${db} is not on ${base}: a new database needs a person."; continue; }
  new="$(jq -r .level "${repo}/${d}/target-patch.json" 2>/dev/null || true)"
  added="$(sed -nE "s#^A\t${d}/patches/##p" <<< "$changes" | sort)"
  [[ "$old" =~ ^[0-9]+$ ]] || { no "${d}/target-patch.json on ${base} has no level."; continue; }
  # Several levels may land together (an index as its own patch after a column), each with its pair.
  [[ "$new" =~ ^[0-9]+$ ]] && [ "$new" -gt "$old" ] || { no "${d}/target-patch.json is ${new:-unreadable}: it must be past ${base}'s ${old}. Another migration may have landed: renumber yours."; continue; }
  # The width of the names on base, with a floor.
  w="$(g ls-tree --name-only "${base}" "${d}/patches/" | sed -nE "s#.*/patch-0*${old}-([0-9]+)\.sql\$#\1#p;s#.*/patch-([0-9]+)-0*${old}\.sql\$#\1#p" | head -1)"
  w="${#w}"; [ "$w" -ge 3 ] || w=3
  want="$(k=$old; while [ "$k" -lt "$new" ]; do N="$(printf "%0${w}d" "$k")" M="$(printf "%0${w}d" $((k + 1)))"; printf 'patch-%s-%s.sql\npatch-%s-%s.sql\n' "$N" "$M" "$M" "$N"; k=$((k + 1)); done | sort)"
  [ "$added" = "$want" ] || { no "${d}/patches: add exactly $(tr '\n' ' ' <<< "$want")(added: $(tr '\n' ' ' <<< "${added:-nothing}"))."; continue; }
  # Follow the database's own pattern: assertPatchLevel when its last forward patch has one.
  prev="$(g show "${base}:${d}/patches/patch-$(printf "%0${w}d" $((old - 1)))-$(printf "%0${w}d" "$old").sql" 2>/dev/null || true)"
  k=$old
  while [ "$k" -lt "$new" ]; do
    N="$(printf "%0${w}d" "$k")" M="$(printf "%0${w}d" $((k + 1)))"
    fwd="patch-${N}-${M}.sql" rev="patch-${M}-${N}.sql"
    f="${repo}/${d}/patches/${fwd}" r="${repo}/${d}/patches/${rev}"
    fs="$(_sql "$f")" rs="$(_sql "$r")"
    last="$(grep -v '^[[:space:]]*$' <<< "$fs" | tail -1)"
    grep -qE "^[[:space:]]*UPDATE[[:space:]]+dbMetadata[[:space:]]+SET[[:space:]]+value[[:space:]]*=[[:space:]]*'0*$((k + 1))'[[:space:]]+WHERE[[:space:]]+name[[:space:]]*=[[:space:]]*'schema-patch-level'[[:space:]]*;" <<< "$last" \
      || no "${fwd} must end with: UPDATE dbMetadata SET value = '$((k + 1))' WHERE name = 'schema-patch-level';"
    if grep -q 'assertPatchLevel' <<< "$prev"; then
      grep -qE "CALL[[:space:]]+assertPatchLevel\('0*${k}'\)" <<< "$fs" || no "${fwd} must start with CALL assertPatchLevel('${k}'), as the patch before it does."
    fi
    [ -z "$rs" ] || no "${rev} must be all comments: comment out each line of the reverse, as the other reverse patches do."
    grep -qE "^[[:space:]]*--[[:space:]]*UPDATE[[:space:]]+dbMetadata[[:space:]]+SET[[:space:]]+value[[:space:]]*=[[:space:]]*'0*${k}'" "$r" \
      || no "${rev} must end with the commented line: -- UPDATE dbMetadata SET value = '${k}' WHERE name = 'schema-patch-level';"
    k=$((k + 1))
  done
done
exit "$bad"
