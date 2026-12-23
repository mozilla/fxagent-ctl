#!/usr/bin/env bash
# Offline check that a QA routine's screenshots and videos reach the ticket of their own finding, and no other place.
# The tickets go to the fake Jira's store; the runner is a local folder.
#   bash lib/routine-media.check.sh
source "$(dirname "$0")/session-check-head.sh"
command -v sqlite3 >/dev/null || { echo "skip: needs sqlite3"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/.." && pwd)"
export FXA_DB="$tmp/fxa.db" FXA_DB_BACKUP_URI="" FXA_FAKE_JIRA=1 FAKE_JIRA_DIR="$tmp/jira" PATH="$root/skills/fxa-ctl-dev/fake-jira:$PATH"
source "$here/db.sh"; source "$here/jira.sh"; source "$here/routines.sh"
errors_record() { echo "$1|$2|$3|$5" >> "$tmp/errs"; }
PIPE_JIRA_PROJECT=FXA PIPE_JIRA_SITE=https://jira.example.com PIPE_JIRA_BASIC=bot@example.com:tok
ws="$tmp/ws"; M="$ws/.fxa-auto-media"; mkdir -p "$M" "$tmp/bin" "$tmp/t"; export TMPDIR="$tmp/t"  # its own, so another run's files do not count
# The runner's shell, on the local folder. macOS has no timeout.
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$tmp/bin/timeout"; chmod +x "$tmp/bin/timeout"
_session_sh() { echo "$1" >> "$tmp/pulls"; [ -z "${RUNNER_DOWN:-}" ] || return 255; PATH="$tmp/bin:$PATH" bash -c "${2//\/workspace/$ws}"; }
put() { printf "$2" > "$M/$1"; }
put a.png '\x89PNG\r\n\x1a\nAAAA'; put b.jpeg '\xff\xd8\xffBBBB'; put c.webp 'RIFF0000WEBPVP8 '; put d.mp4 '\0\0\0\x18ftypisom'; put e.webm '\x1a\x45\xdf\xa3....webm'
put shell.png '#!/bin/sh\necho hi'; put webm-named.mp4 '\x1a\x45\xdf\xa3....webm'; put page.html '<p>'; put leak.png '\x89PNG\r\n\x1a\nSECRET'; : > "$M/empty.png"
echo "host secret" > "$ws/outside.png"; ln -s "$ws/outside.png" "$M/link.png"
cfg='{"name": "QA", "template": "qa-explore", "repos": ["a/b"]}'
report() { # report <findings as JSON>
  python3 - "$1" > "$tmp/r.md" <<'PY'
import json, sys
f = json.loads(sys.argv[1])
for n, i in enumerate(f):
    f[n] = {"severity": "HIGH", "title": f"Bug {n}", "file": f"a/f{n}.ts:3", "symbol": f"s{n}", **i}
print("```fxa-findings\n" + json.dumps(f) + "\n```")
PY
}
fresh() { rm -rf "$tmp/jira"; mkdir "$tmp/jira"; rm -f "$tmp/errs" "$tmp/pulls"; }
file() { fresh; report "$1"; _routine_file_findings 7 "$tmp/r.md" "${2:-$cfg}" agent-qa01; }
got() { jq -r '[.attachments[]?.filename] | join(",")' "$tmp/jira/$1.json"; }
said() { jq -r '.comments | join("|")' "$tmp/jira/$1.json"; }

out="$(file '[{"media": ["a.png", "d.mp4"]}, {"media": ["/workspace/.fxa-auto-media/b.jpeg", "c.webp", "e.webm", "b.jpeg"]}]')"
check "each finding's files go to its own ticket, each once, and no comment is needed" "a.png,d.mp4|b.jpeg,c.webp,e.webm||" "$(got FXA-90001)|$(got FXA-90002)|$(said FXA-90001)|$(said FXA-90002)"
check "the bytes that arrive are the runner's" "yes|yes" "$(cmp -s "$M/a.png" "$tmp/jira/files/FXA-90001/1-a.png" && echo yes)|$(cmp -s "$M/e.webm" "$tmp/jira/files/FXA-90002/3-e.webm" && echo yes)"
check "the report counts the files" "Media on FXA-90001: 2 attached.|Media on FXA-90002: 3 attached." "$(grep '^Media' <<< "$out" | paste -sd'|' -)"

out="$(file '[{"media": ["a.png", "link.png", "../outside.png", "/etc/x.png", "a;id.png", "page.html", "gone.png", "shell.png"]}]')"
check "a link, a path, a bad name, another type, a file that is not there and a false type are not attached" "a.png" "$(got FXA-90001)"
check "the ticket names each missing file and why" "1|1|1|1|1" \
  "$(said FXA-90001 | grep -c 'link.png (not a plain file')|$(said FXA-90001 | grep -c '\.\./outside.png (not a png')|$(said FXA-90001 | grep -c 'a?id.png (not a png')|$(said FXA-90001 | grep -c 'gone.png (not a plain file')|$(said FXA-90001 | grep -c 'shell.png (its content is not the type')"
check "the report has the count and the reasons, and no file name; the error log too" "1|0|1" \
  "$(grep -c '^Media on FXA-90001: 1 attached, 7 missing (' <<< "$out")|$(grep -cE 'link|outside|gone|shell' <<< "$out")|$(grep -c '^routine|media_missing|agent-qa01|FXA-90001: ' "$tmp/errs")"
file '[{"media": ["webm-named.mp4", "empty.png"]}]' >/dev/null
check "a WebM named mp4 and an empty file are not attached" "|1|1" "$(got FXA-90001)|$(said FXA-90001 | grep -c 'webm-named.mp4 (its content')|$(said FXA-90001 | grep -c 'empty.png (the runner did not give it')"
mv "$M" "$ws/real"; ln -s "$ws/real" "$M"
file '[{"media": ["a.png"]}]' >/dev/null; check "a media folder that is a link gives nothing" "" "$(got FXA-90001)"
rm "$M"; mv "$ws/real" "$M"

file '[{"media": ["a.png", "b.jpeg", "c.webp", "d.mp4", "e.webm"]}]' >/dev/null
check "at most 4 files for a finding" "a.png,b.jpeg,c.webp,d.mp4|1" "$(got FXA-90001)|$(said FXA-90001 | grep -c 'e.webm (over the limit of 4 files)')"
ROUTINE_MEDIA_IMAGE_B=5 ROUTINE_MEDIA_VIDEO_B=11
file '[{"media": ["a.png", "e.webm"]}]' >/dev/null
check "an image over its limit and a video over its own are not attached" "|1|1" "$(got FXA-90001)|$(said FXA-90001 | grep -c 'a.png (over 10 MB)')|$(said FXA-90001 | grep -c 'e.webm (over 50 MB)')"
ROUTINE_MEDIA_IMAGE_B=10485760 ROUTINE_MEDIA_VIDEO_B=52428800
out="$(file '[{}, {"media": ["d.mp4"]}]')"
check "a finding with no screenshot is filed, and its ticket and the report say so" "Media missing from this ticket (routine run 7): a screenshot (the run gave none).|d.mp4|1|2" \
  "$(said FXA-90001)|$(got FXA-90002)|$(said FXA-90002 | grep -c 'a screenshot (the run gave none)')|$(grep -c 'missing (the run gave none)' <<< "$out")"

# Security: no ticket, no pull of its media, and its media on no other ticket, also when the finding is LOW or has no file.
out="$(file '[{"media": ["a.png", "leak.png"]}, {"security": true, "severity": "LOW", "media": ["leak.png"]}, {"security": true, "file": "x", "media": ["./b.jpeg"]}, {"media": ["b.jpeg", "c.webp"]}, {"security": true, "media": ["e.webm"]}]')"
check "a security finding's media reach no ticket and are not even read" "a.png|c.webp|2|2" "$(got FXA-90001)|$(got FXA-90002)|$(ls "$tmp/jira" | grep -c '^FXA-')|$(grep -c . "$tmp/pulls")"
check "the other ticket and the report do not name the file or say that it is about security" "Media missing from this ticket (routine run 7): one file (kept back by the host).|0" \
  "$(said FXA-90001)|$(grep '^Media' <<< "$out" | grep -ciE 'security|leak')"
file '[{"symbol": "s", "file": "a/b.ts:1", "media": ["a.png"]}, {"symbol": "s", "file": "a/b.ts:2", "security": true}, {"media": ["a.png", "c.webp"]}]' >/dev/null
check "a finding that a security one repeats keeps its media back too" "c.webp" "$(got FXA-90001)"

# A finding that already has a ticket attaches nothing to it.
file '[{"media": ["a.png"]}]' >/dev/null
out="$(_routine_file_findings 8 "$tmp/r.md" "$cfg" agent-qa01)"
check "found again: no second attachment, and no media line" "a.png|0|1" "$(got FXA-90001)|$(grep -c '^Media' <<< "$out")|$(grep -c '^Found again: FXA-90001' <<< "$out")"
report '[{"file": "z/z.ts:1", "duplicate_of": "FXA-90001", "media": ["b.jpeg"]}]'; _routine_file_findings 9 "$tmp/r.md" "$cfg" agent-qa01 >/dev/null
check "a duplicate_of attaches nothing to that ticket" "a.png|1" "$(got FXA-90001)|$(ls "$tmp/jira" | grep -c '^FXA-')"
out="$(file '[{"media": ["a.png"], "attack": "an attacker sends a crafted request"}]' '{"name": "R", "template": "security-review", "repos": ["a/b"]}')"
check "another template attaches nothing and says nothing" "|0|" "$(got FXA-90001)|$(grep -c '^Media' <<< "$out")|$(said FXA-90001)"

# Failures keep the ticket. up: what each upload does, one word a try: ok, lost (stored, but no answer), no (refused).
real="$(declare -f jira_attach)"; eval "real_$real"
jira_attach() { local w; echo x >> "$tmp/tries"; w="$(sed -n "$(grep -c . "$tmp/tries")p" <<< "${up// /$'\n'}")"
  [ "$w" = no ] || real_jira_attach "$@"; [ "$w" = ok ]; }
try() { up="$1"; rm -f "$tmp/tries"; out="$(file '[{"media": ["a.png"]}]')"; echo "$(got FXA-90001)|$(grep -c . "$tmp/tries")|$(grep -c '^Filed FXA-90001' <<< "$out")|$(said FXA-90001)"; }
check "a refused upload is tried once more" "a.png|2|1|" "$(try "no ok")"
check "an upload that Jira kept but did not answer is not sent again" "a.png|1|1|" "$(try "lost ok")"
check "two refusals: the ticket stays, and says which file is missing" "|2|1|Media missing from this ticket (routine run 7): a.png (Jira did not take it)." "$(try "no no")"
eval "$(declare -f _jira_rest | sed '1s/_jira_rest/rest_ok/')"
_jira_rest() { case "$1 $2" in "GET "*fields=attachment) return 22 ;; esac; rest_ok "$@"; }
check "when Jira cannot say if it has the file, there is no second try" "a.png|1|1|Media missing from this ticket (routine run 7): a.png (Jira did not confirm the upload)." "$(try "lost ok")"
_jira_rest() { case "$1 $2" in "POST "*/comment) return 22 ;; esac; rest_ok "$@"; }
try "no no" >/dev/null; out="$(up="no no"; rm -f "$tmp/tries"; file '[{"media": ["a.png"]}]')"
check "a failed note is in the report" "1" "$(grep -c 'The note about it on the ticket failed.' <<< "$out")"
eval "$(declare -f rest_ok | sed '1s/rest_ok/_jira_rest/')"; eval "$real"
out="$(RUNNER_DOWN=1 file '[{"media": ["a.png"]}, {"media": ["b.jpeg"]}]')"
check "a runner that does not answer costs no ticket" "2|1" "$(grep -c '^Filed' <<< "$out")|$(said FXA-90002 | grep -c 'b.jpeg (the runner did not give it)')"
out="$(ROUTINE_MEDIA_BUDGET_S=1 file '[{"media": ["a.png"]}]')"
check "with no time left the ticket is filed and the file is named as missing" "1|1|0" "$(grep -c '^Filed' <<< "$out")|$(said FXA-90001 | grep -c 'no time was left')|$(cat "$tmp/pulls" 2>/dev/null | grep -c .)"
check "no temporary copy stays on the host" "0" "$(ls -d "$TMPDIR"/fxa-media.* 2>/dev/null | grep -c .)"

# The rule in the prompt.
echo '{"a/b": {"start": null, "head": "1111111111111111111111111111111111111111"}}' > "$tmp/heads.json"
asks() { jq -c "$1 | .prompt = \"look\"" <<< "$cfg" > "$tmp/c.json"; python3 "$here/routine.py" prompt "$tmp/c.json" "$tmp/heads.json" t abcdef012345 | grep -c 'Each finding also has media'; }
check "only a QA run that files tickets is asked for media" "1|0|0" "$(asks '.mode = "tickets"')|$(asks '.mode = "report"')|$(asks '.mode = "tickets" | .template = "code-review"')"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
