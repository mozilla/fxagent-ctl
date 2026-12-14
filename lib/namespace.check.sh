#!/usr/bin/env bash
# Offline check of the Namespace Mac lifecycle with a fake nsc and gcloud: create keeps the id, a second
# create reuses it, destroy forgets it, gc destroys only what no live runner owns.
#   bash lib/namespace.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
LOG_DIR="$tmp/logs"; mkdir -p "$LOG_DIR"
_retry() { "$@"; }
gcloud() { echo idtoken; }
calls="$tmp/calls"; : > "$calls"
# The fake nsc: create writes JSON to --output_json_to; list prints $tmp/live, a line each: id [host] [created].
# A line with only an id is a Mac of this host from 2020.
nsc() {
  echo "$*" >> "$calls"
  case "$1" in
    auth) return 0 ;;
    create) local f="" a="" r=""; r="$(cat "$tmp/region" 2>/dev/null)"
      for a in "$@"; do [ "$f" = 1 ] && { jq -n --arg id "macid$(wc -l < "$calls" | tr -d ' ')x" --arg ep "${r:+wss://gate.$r.nscluster.cloud/macid/22}" \
        '{cluster_id: $id, ssh_proxy_endpoint: $ep, service_state: [{name: "vnc", credentials: {password: "SECRETPW"}}]}' > "$a"; f=""; }
        [ "$a" = --output_json_to ] && f=1; done
      return 0 ;;
    destroy) sed -i.bak "/^$2\$/d" "$tmp/live" 2>/dev/null; return 0 ;;
    list) [ -s "$tmp/live" ] || { echo null; return 0; }; jq -Rn '[inputs | split(" ") | {cluster_id: .[0],
      created_at: (.[2] // "2020-01-01T00:00:00.123456789Z"), labels: {"fxa-run": "x", "fxa-host": (.[1] // "host-a")}}]' < "$tmp/live" ;;
  esac
}
: > "$tmp/live"
FXA_NS_HOST_LABEL='Host-A!'
# shellcheck source=/dev/null
source "$here/namespace.sh"
FXA_NS_WORKSPACE=ws1 FXA_NS_REGION=us; echo "ssh-ed25519 AAAA k" > "$tmp/k.pub"

check "no workspace: no Mac" 1 "$(FXA_NS_WORKSPACE='' ns_create agent-a "$tmp/k.pub" >/dev/null 2>&1; echo $?)"
check "a bad runner name is refused" 1 "$(ns_create 'a;b' "$tmp/k.pub" >/dev/null 2>&1; echo $?)"
id="$(ns_create agent-a "$tmp/k.pub")"; echo "$id" >> "$tmp/live"
check "create prints an id" 1 "$([ -n "$id" ] && echo 1)"
check "create keeps the id" "$id" "$(head -1 "$LOG_DIR/agent-a.ns")"
check "create passes the label, the key and a duration" 1 "$(grep -c -- "--ssh_key $tmp/k.pub --label fxa-run=agent-a" "$calls" | tr -d ' ')"
check "create labels the Mac with its host" 1 "$(grep -c -- '--label fxa-host=host-a ' "$calls")"
check "create sets the backstop duration" 1 "$(grep -c -- '--ephemeral --duration 120m' "$calls")"
n="$(grep -c '^create' "$calls")"
check "a second create reuses the Mac" "$id|$n" "$(ns_create agent-a "$tmp/k.pub")|$(grep -c '^create' "$calls")"
check "with no endpoint from Namespace, FXA_NS_REGION" "${id}@ssh.us.namespace.so" "$(ns_endpoint agent-a)"
check "the create's JSON (it holds the VNC password) is not kept" 0 "$(grep -rl SECRETPW "$LOG_DIR" "${TMPDIR:-/tmp}"/fxa-ns-* 2>/dev/null | wc -l | tr -d ' ')"
echo iad4-a > "$tmp/region"; rm -f "$LOG_DIR/agent-r.ns"
r="$(ns_create agent-r "$tmp/k.pub")"
check "the endpoint uses the Mac's own region" "${r}@ssh.iad4-a.namespace.so" "$(ns_endpoint agent-r)"
ns_destroy agent-r; rm -f "$tmp/region"
ns_destroy agent-a
check "destroy forgets the id" "no" "$([ -f "$LOG_DIR/agent-a.ns" ] && echo yes || echo no)"
check "destroy of a gone runner is a success" 0 "$(ns_destroy agent-a; echo $?)"

b="$(ns_create agent-b "$tmp/k.pub")"; echo "$b" >> "$tmp/live"
c="$(ns_create agent-c "$tmp/k.pub")"; echo "$c" >> "$tmp/live"
echo stray9 >> "$tmp/live"
echo "other9 host-b" >> "$tmp/live"
echo "young9 host-a $(jq -nr 'now - 60 | todate')" >> "$tmp/live"
echo "noage9 host-a unknown" >> "$tmp/live"
echo boxid9 > "$LOG_DIR/devbox-u.ns"; echo boxid9 >> "$tmp/live"
ns_gc agent-c
check "gc leaves a person's dev box running" 0 "$(grep -c '^destroy boxid9' "$calls")"
check "gc destroys a runner's Mac that is not live" no "$([ -f "$LOG_DIR/agent-b.ns" ] && echo yes || echo no)"
check "gc keeps a live runner's Mac" "$c" "$(head -1 "$LOG_DIR/agent-c.ns")"
check "gc destroys a labelled Mac with no runner" 1 "$(grep -c '^destroy stray9' "$calls")"
check "gc leaves another host's Mac running" 0 "$(grep -c '^destroy other9' "$calls")"
check "gc leaves a Mac younger than 15 minutes running" 0 "$(grep -c '^destroy young9' "$calls")"
check "gc leaves a Mac of unknown age running" 0 "$(grep -c '^destroy noage9' "$calls")"
check "a Mac in the list is not gone" 1 "$(_ns_gone young9; echo $?)"
check "no answer from Namespace is not gone" 1 "$(nsc() { return 1; }; _ns_gone gone9; echo $?)"
check "gc leaves the live Mac running" 0 "$(grep -c "^destroy $c" "$calls")"
check "list null: gc still succeeds" 0 "$(: > "$tmp/live"; ns_gc; echo $?)"
exit "$fail"
