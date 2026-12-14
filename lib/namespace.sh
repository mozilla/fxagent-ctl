#!/bin/bash
# A Namespace macOS instance is an iOS run's device: Xcode, the simulator and the Firefox iOS build.
# The agent and the FxA stack stay on the Linux runner, which drives the Mac over ssh (templates/ios).
# Only the host calls these: it holds the Namespace login (GCP workload federation), a runner never does.
#   ns_create <runner> <pubkey file>   ns_endpoint <runner>   ns_destroy <runner>   ns_gc <live runner>...

FXA_NS_SHAPE="${FXA_NS_SHAPE:-macos/arm64:6x14}"
FXA_NS_SELECTORS="${FXA_NS_SELECTORS:-macos.version=27.x}"
# The ssh endpoint is <instance-id>@ssh.<region>.namespace.so. The region differs from one Mac to the next,
# so it comes from each create; FXA_NS_REGION is only the fallback.
FXA_NS_REGION="${FXA_NS_REGION:-}"
FXA_NS_WORKSPACE="${FXA_NS_WORKSPACE:-}"
# Namespace destroys the instance at this age even if the host never does.
FXA_NS_MINUTES="${FXA_NS_MINUTES:-120}"
# Mac minutes cost by list price (6x14 pay as you go), for the run's cost line.
FXA_NS_MINUTE_USD="${FXA_NS_MINUTE_USD:-0.09}"

# The host that made a Mac: hosts share one Namespace workspace, and each cleans up only its own Macs.
FXA_NS_HOST_LABEL="$(printf '%s' "${FXA_NS_HOST_LABEL:-$(hostname -s)}" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-' | cut -c1-63)"
# gc leaves a Mac with no id file alone until this age: its create may still be running.
FXA_NS_GC_MINUTES="${FXA_NS_GC_MINUTES:-15}"

_ns_id_file() { printf '%s/%s.ns' "$LOG_DIR" "$1"; }

# _ns_login   A Namespace token from the host's GCP identity. A token lasts at most an hour, so each call renews it.
_ns_login() {
  [ -n "$FXA_NS_WORKSPACE" ] || { echo "ERROR: FXA_NS_WORKSPACE is not set: an iOS run needs a Namespace workspace" >&2; return 1; }
  local t=""
  t="$(gcloud auth print-identity-token --audiences=https://federation.namespaceapis.com 2>/dev/null)" && [ -n "$t" ] \
    || { echo "ERROR: no GCP identity token for Namespace" >&2; return 1; }
  nsc auth exchange-oidc-token --token "$t" --tenant_id "$FXA_NS_WORKSPACE" >/dev/null 2>&1 \
    || { echo "ERROR: Namespace refused the GCP identity (check the trust relationship)" >&2; return 1; }
}

# ns_create <runner> <pubkey file>   Start the runner's Mac; prints its instance id. The id and its ssh host go
# beside the runner's metadata. The create's own JSON holds the Mac's VNC password, so only those two are kept.
ns_create() {
  local name="$1" pub="$2" out="" id="" host=""
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { echo "ERROR: bad runner name '$name'" >&2; return 1; }
  [ -s "$pub" ] || { echo "ERROR: no public key at $pub" >&2; return 1; }
  [ -s "$(_ns_id_file "$name")" ] && { head -1 "$(_ns_id_file "$name")"; return 0; }
  _ns_login || return 1
  mkdir -p "$LOG_DIR"
  out="$(mktemp "${TMPDIR:-/tmp}/fxa-ns-XXXXXX")"; chmod 600 "$out"
  # Not retried: a create that timed out may still have made a Mac. ns_gc finds it by its label.
  nsc create --machine_type "$FXA_NS_SHAPE" --selectors "$FXA_NS_SELECTORS" --ephemeral --duration "${FXA_NS_MINUTES}m" --wait_timeout 5m \
    --ssh_key "$pub" --label "fxa-run=${name}" --label "fxa-host=${FXA_NS_HOST_LABEL}" --purpose "fxa ios run ${name}" --output_json_to "$out" >/dev/null 2>&1 || true
  id="$(jq -r '.cluster_id // empty' "$out" 2>/dev/null)"
  # ssh_proxy_endpoint is wss://gate.<region>.nscluster.cloud/<id>/22; plain ssh goes to ssh.<region>.namespace.so.
  host="$(jq -r '.ssh_proxy_endpoint // empty' "$out" 2>/dev/null | sed -nE 's#^wss://gate\.([a-z0-9-]+)\.nscluster\.cloud(/.*)?$#ssh.\1.namespace.so#p')"
  rm -f "$out"
  [[ "$id" =~ ^[a-z0-9]{6,40}$ ]] || { echo "ERROR: Namespace did not start a Mac for ${name}" >&2; return 1; }
  [ -n "$host" ] || host="ssh.${FXA_NS_REGION}.namespace.so"
  printf '%s\n%s\n' "$id" "$host" > "$(_ns_id_file "$name")"
  printf '%s\n' "$id"
}

# ns_endpoint <runner>   The plain ssh destination of the runner's Mac: <instance-id>@ssh.<region>.namespace.so.
ns_endpoint() {
  local f="" id="" host=""
  f="$(_ns_id_file "$1")"; [ -s "$f" ] || return 1
  id="$(sed -n 1p "$f")"; host="$(sed -n 2p "$f")"
  [[ "$host" =~ ^ssh\.[a-z0-9-]{2,20}\.namespace\.so$ ]] || { echo "ERROR: no ssh host for Namespace instance $id" >&2; return 1; }
  printf '%s@%s\n' "$id" "$host"
}

# ns_destroy <runner>   Destroy the runner's Mac. Safe to repeat; a Mac that is already gone is a success.
ns_destroy() {
  local f="" id=""
  f="$(_ns_id_file "$1")"; id="$(sed -n 1p "$f" 2>/dev/null)"; [ -f "$f" ] || return 0
  [ -n "$id" ] || { rm -f "$f"; return 0; }
  _ns_login || return 1
  if _retry nsc destroy "$id" --force >/dev/null 2>&1 || _ns_gone "$id"; then rm -f "$f"; return 0; fi
  echo "ERROR: could not destroy Namespace instance $id (runner $1)" >&2; return 1
}

# _ns_gone <id>   Namespace answers, and no running instance has this id.
_ns_gone() {
  local l=""
  l="$(nsc list --all -o json 2>/dev/null)" && [ -n "$l" ] || return 1
  printf '%s' "$l" | jq -e --arg id "$1" 'all((. // [])[]; .cluster_id != $id)' >/dev/null 2>&1
}

# _ns_live_ids   The ids of this host's running Macs that are old enough for gc, one a line. An unknown age is too young.
_ns_live_ids() {
  # nsc list prints null, not [], when nothing runs; --all includes instances an API client made.
  nsc list --all -o json 2>/dev/null | jq -r --arg host "$FXA_NS_HOST_LABEL" --argjson min "$FXA_NS_GC_MINUTES" '
    (. // [])[] | (.labels // {}) as $l
    | select($host != "" and ($l | has("fxa-run")) and $l["fxa-host"] == $host)
    | (try (.created_at | sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) as $t
    | select($t != null and now - $t >= $min * 60) | .cluster_id // empty' 2>/dev/null || true
}

# ns_gc <live runner>...   Destroy every Mac whose runner is not in the list: a crashed boot, a lost finish.
ns_gc() {
  local live=" $* " f="" name="" id=""
  _ns_login || return 1
  for f in "$LOG_DIR"/*.ns; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .ns)"
    case "$live" in *" $name "*) continue ;; esac
    case "$name" in devbox-*) continue ;; esac  # a person's Mac (lib/ios-devbox.sh) has no runner
    ns_destroy "$name" || true
  done
  # A Mac with no id file: a create that timed out after Namespace made it.
  for id in $(_ns_live_ids); do
    grep -qx "$id" "$LOG_DIR"/*.ns 2>/dev/null && continue  # line 1 of a runner's file
    nsc destroy "$id" --force >/dev/null 2>&1 || true
  done
}
