#!/bin/bash

if [ -z "${FXA_IMAGE_NAME:-}" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
fi

vm_name() {
  local name="$1"
  echo "${VM_PREFIX}-${name}"
}

# vm_batch_start / vm_batch_flush <name>
#   A backend can queue vm_exec calls between these and run them in one ssh. The default is a no-op.
vm_batch_start() { :; }
vm_batch_flush() { :; }

# vm_backend_load
#   Resolve FXA_VM_BACKEND once and source the backend. Runs after flag parsing,
#   because --backend arrives after this file is sourced.
vm_backend_load() {
  [ -n "${_FXA_VM_BACKEND_LOADED:-}" ] && return 0
  local backend="${FXA_VM_BACKEND:-${PIPE_VM_BACKEND:-tart}}"
  case "$backend" in
    tart|gce) ;;
    *) echo "ERROR: FXA_VM_BACKEND='${backend}' is not tart or gce." >&2; return 1 ;;
  esac
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/vm-${backend}.sh" || return 1
  FXA_VM_BACKEND="$backend"
  _FXA_VM_BACKEND_LOADED=1
  _vm_ios_wrap
}

# _vm_ios_wrap   A runner's delete also destroys its iOS Mac, and gc destroys a Mac no runner owns
# (lib/ios.sh). Wraps whichever backend loaded, Firecracker included.
_vm_ios_wrap() {
  declare -F ios_runner_gone >/dev/null || return 0
  declare -F _vm_backend_delete >/dev/null && return 0
  eval "$(declare -f vm_delete | sed '1s/^vm_delete /_vm_backend_delete /')"
  eval "$(declare -f vm_gc | sed '1s/^vm_gc /_vm_backend_gc /')"
  vm_delete() { _vm_backend_delete "$@"; local rc=$?; ios_runner_gone "$1"; return "$rc"; }
  vm_gc() {
    _vm_backend_gc "$@"; local f="" live=""
    for f in "${LOG_DIR}"/*.meta; do [ -e "$f" ] && live="$live $(basename "$f" .meta)"; done
    ls "${LOG_DIR}"/*.ns >/dev/null 2>&1 && { ns_gc $live || true; }
    return 0
  }
}
