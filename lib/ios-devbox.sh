#!/bin/bash
# A Namespace Mac that a person drives: Xcode, an iPhone simulator, ssh and a screen, with no agent and no runner.
# It uses the iOS run's pieces (lib/namespace.sh, lib/ios.sh, templates/ios/ios) with the person's own nsc login.
#   ios-devbox up [--minutes N] [--stack] [--egress]   ios-devbox status   ios-devbox down

_devbox_name() { printf 'devbox-%s' "$(id -un | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-' | cut -c1-50)"; }

_devbox_ios() { FXA_IOS_CONF="${LOG_DIR}/$1.ios-conf" "${SANDBOX_ROOT}/templates/ios/ios" "${@:2}"; }

# _devbox_help <name>   How to drive the Mac.
_devbox_help() {
  local name="$1" id="" ep="" ios=""
  ep="$(ns_endpoint "$name")" || return 1; id="${ep%%@*}"
  ios="FXA_IOS_CONF='${LOG_DIR}/${name}.ios-conf' '${SANDBOX_ROOT}/templates/ios/ios'"
  cat <<EOF
Mac ${id} (Namespace destroys it at the end of its time)
  Shell:   nsc ssh ${id}
           ssh -i '${LOG_DIR}/${name}.ios-key' -o IdentitiesOnly=yes -o UserKnownHostsFile='${LOG_DIR}/${name}.ios-known' ${ep}
  Screen:  nsc vnc ${id}      (it opens the session and gives the password)
  Stack:   ${ios} up       (the Mac's localhost:3030, :9000 and the rest are this machine's)
  Build:   FXA_IOS_LOCAL_ROOT=<your firefox-ios> ${ios} build
  Stop:    fxa-sandbox-ctl ios-devbox down
EOF
}

_devbox_up() {
  local name="$1" minutes=120 stack="" egress=0 xc="" err=""; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --minutes) minutes="${2:-}"; shift; [ $# -eq 0 ] || shift ;;
      --stack) stack=1; shift ;;
      --egress) egress=1; shift ;;
      *) echo "ERROR: unknown option: $1" >&2; return 1 ;;
    esac
  done
  [[ "$minutes" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$minutes" -le 180 ] || { echo "ERROR: --minutes is 1 to 180" >&2; return 1; }
  _ns_login || return 1
  if [ -s "$(_ns_id_file "$name")" ]; then
    if _ns_gone "$(head -1 "$(_ns_id_file "$name")")"; then ios_runner_gone "$name"
    else echo "The dev box is already up."; _devbox_help "$name"; return; fi
  fi
  xc="$(_ios_xcode_version "")" || xc="${FXA_IOS_XCODE_DEFAULT:-27.1}"
  echo "Starting a Mac for ${minutes} minutes (Xcode ${xc}). This takes a few minutes."
  if ! err="$(FXA_NS_MINUTES="$minutes" FXA_IOS_MAC_EGRESS="$egress" _ios_mac_up "$name" "$xc" 2>&1)"; then
    echo "ERROR: the Mac did not start: ${err}" >&2; ios_runner_gone "$name"; return 1
  fi
  { printf 'IOS_ENDPOINT=%s\nIOS_KEY=%q\n' "$(ns_endpoint "$name")" "${LOG_DIR}/${name}.ios-key"
    printf 'IOS_LOCAL_ROOT="${FXA_IOS_LOCAL_ROOT:-$HOME/firefox-ios}"\n'; cat "${LOG_DIR}/${name}.ios-env"; } > "${LOG_DIR}/${name}.ios-conf"
  _devbox_help "$name"
  [ -z "$stack" ] || { _devbox_ios "$name" up && echo "Tunnel up: the Mac's localhost FxA ports reach this machine."; }
}

cmd_ios_devbox() {
  local name="" id="" sub="${1:-}"; [ $# -eq 0 ] || shift
  name="$(_devbox_name)"
  # A person's own login, not the manager's GCP identity.
  _ns_login() { nsc auth check-login >/dev/null 2>&1 || { echo "ERROR: not logged in to Namespace: run nsc login" >&2; return 1; }; }
  case "$sub" in
    up) _devbox_up "$name" "$@" ;;
    status)
      [ -s "$(_ns_id_file "$name")" ] || { echo "No dev box."; return 0; }
      _ns_login || return 1
      if _ns_gone "$(head -1 "$(_ns_id_file "$name")")"; then echo "The dev box is gone: its time ended."; ios_runner_gone "$name"; return; fi
      _devbox_help "$name" ;;
    down)
      [ -s "$(_ns_id_file "$name")" ] || { echo "No dev box."; return 0; }
      id="$(head -1 "$(_ns_id_file "$name")")"
      [ ! -f "${LOG_DIR}/${name}.ios-conf" ] || _devbox_ios "$name" down || true
      ios_runner_gone "$name"
      for _ in 1 2 3 4 5 6; do _ns_gone "$id" && { echo "The dev box ${id} is gone."; return 0; }; sleep "${FXA_DEVBOX_POLL:-5}"; done
      echo "ERROR: Namespace still lists ${id}: run nsc destroy ${id} --force" >&2; return 1 ;;
    *) echo "Usage: fxa-sandbox-ctl ios-devbox up [--minutes N] [--stack] [--egress] | status | down" >&2; return 1 ;;
  esac
}
