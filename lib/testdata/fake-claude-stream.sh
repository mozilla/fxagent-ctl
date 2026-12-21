#!/usr/bin/env bash
# A fake `claude -p` in stream-json mode: reads one JSON line at a time on stdin, writes events on stdout.
# FAKE_NO_INTERRUPT=1: no control_response, and an interrupt does not cut a SLOW turn short.
set -u
# FAKE_KEY_PROBE=<file>: write set or unset for ANTHROPIC_API_KEY (never the value).
[ -z "${FAKE_KEY_PROBE:-}" ] || { [ -n "${ANTHROPIC_API_KEY:-}" ] && echo set || echo unset; } > "$FAKE_KEY_PROBE"
init='{"type":"system","subtype":"init","session_id":"fake-sid-0001"}'
bad() { echo 'Error parsing streaming input line'; exit 1; }
is_interrupt() { [ "$(jq -r '.request.subtype // empty' <<< "$1" 2>/dev/null)" = interrupt ]; }
respond() { [ "${FAKE_NO_INTERRUPT:-}" = 1 ] || jq -cn --arg r "$1" '{type:"control_response",response:{subtype:"success",request_id:$r}}'; }

# Like the real binary: a resumed conversation already has the uuid "boot" and skips that line.
seen=""; case " $* " in *" --resume "*) seen=boot ;; esac
while IFS= read -r line; do
  [ -n "$line" ] || continue
  type="$(jq -r '.type // empty' <<< "$line" 2>/dev/null)" || bad
  case "$type" in
    control_request)
      is_interrupt "$line" && respond "$(jq -r .request_id <<< "$line")" ;;
    user)
      [ -n "$(jq -r '.message.role // empty' <<< "$line")" ] || bad
      u="$(jq -r .uuid <<< "$line")"; t="$(jq -r '.message.content' <<< "$line")"
      if [ "$u" = "$seen" ]; then
        jq -cn --arg u "$u" '{type:"user",uuid:$u,isReplay:true}'; jq -cn --arg u "$u" '{type:"command_lifecycle",command_uuid:$u,state:"completed"}'; continue
      fi
      echo "$init"
      jq -cn --arg u "$u" '{type:"user",uuid:$u,isReplay:true}'
      cut=""
      case "$t" in SLOW*)
        # bash 3.2 has no fractional read -t: five 1 s reads.
        for _ in 1 2 3 4 5; do
          if IFS= read -r -t 1 more; then
            if is_interrupt "$more" && [ "${FAKE_NO_INTERRUPT:-}" != 1 ]; then respond "$(jq -r .request_id <<< "$more")"; cut=1; break; fi
          fi
        done ;;
      esac
      if [ -n "$cut" ]; then
        jq -cn --arg u "$u" '{duration_ms:1,type:"result",subtype:"error_during_execution",is_error:true,result:"",user_message_uuids:[$u]}'
      else
        # The text goes by stdin: Linux caps one argument at 128 KB.
        printf '%s' "$t" | jq -Rsc --arg u "$u" '{duration_ms:1,type:"result",subtype:"success",result:("echo: "+.),user_message_uuids:[$u],total_cost_usd:0.01}'
      fi
      case "$t" in BG*) echo "$init"; echo '{"duration_ms":1,"type":"result","subtype":"success","result":"bg done","user_message_uuids":[]}' ;; esac ;;
    *) bad ;;
  esac
done
