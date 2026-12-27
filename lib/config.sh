#!/bin/bash

# Re-sourcing would fail on the readonly assignments.
[ -n "${_FXA_CONFIG_LOADED:-}" ] && return 0
_FXA_CONFIG_LOADED=1

# A retry, then the caller's own error path. Only for calls that are safe to repeat:
# a comment post calls `command gh` or `command acli` directly.
_retry() { local d; for d in 3 9 0; do "$@" && return 0; [ "$d" = 0 ] && return 1; sleep "$d"; done; }
gh()   { _retry command gh "$@"; }
acli() { _retry command acli "$@"; }

# _jira_sa   The Jira login is an Atlassian service account: its token works only through the API gateway.
# With FXA_FAKE_JIRA=1 the fake acli takes every call, so no REST path runs.
_jira_sa() { [ "${FXA_FAKE_JIRA:-}" != 1 ] && [[ "${PIPE_JIRA_BASIC:-}" == *@serviceaccount.atlassian.com:* ]]; }

# _jira_api   The REST base: the site, or for a service account the gateway with the site's cloud ID.
# Callers run it in $(...), so the ID is kept in a file (it is public: the site serves it to anyone).
# The file is in this user's own cache dir: in a shared /tmp another user could plant another tenant's ID.
_jira_api() {
  local site="${PIPE_JIRA_SITE:-${FXA_JIRA_SITE_URL:-https://mozilla-hub.atlassian.net}}" d f id=""
  # Fake Jira: a REST call that bypasses acli fails, as with Jira down, and reaches no real site.
  [ "${FXA_FAKE_JIRA:-}" = 1 ] && { echo "http://127.0.0.1:9"; return 0; }
  _jira_sa || { printf '%s\n' "$site"; return 0; }
  d="${HOME}/.cache/fxa"; mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null || true
  f="$d/jira-cloud-id.$(printf '%s' "${site#https://}" | tr -c 'a-z0-9.-' _)"
  [ -O "$f" ] && id="$(cat "$f" 2>/dev/null)" || id=""
  if ! [[ "$id" =~ ^[0-9a-f-]{36}$ ]]; then
    id="$(curl -sSf --max-time 20 "${site}/_edge/tenant_info" 2>/dev/null | jq -r '.cloudId // empty')" || id=""
    [[ "$id" =~ ^[0-9a-f-]{36}$ ]] || { echo "ERROR: no cloud ID for ${site}" >&2; return 1; }
    printf '%s' "$id" > "$f" 2>/dev/null || true
  fi
  printf 'https://api.atlassian.com/ex/jira/%s\n' "$id"
}

# _lock_take_stale <lock dir> <secs>   Remove a lock dir older than <secs>, one taker at a time (<lock>.take):
# a second taker that judged the old lock stale must not remove the lock the first one just took.
_lock_take_stale() {
  local d="$1" t="$1.take" m
  [ -d "$d" ] || return 0
  # ponytail: a taker that died inside the take leaves .take; one older than 60 s is taken over, no finer lock.
  m="$(_mtime "$t" 2>/dev/null)" && [ -n "$m" ] && [ $(( $(date +%s) - m )) -gt 60 ] && rmdir "$t" 2>/dev/null
  mkdir "$t" 2>/dev/null || return 0
  # The holder can remove the lock between the -d and the stat: no time then means not stale.
  m="$(_mtime "$d" 2>/dev/null)" && [ -n "$m" ] && [ $(( $(date +%s) - m )) -gt "$2" ] && rmdir "$d" 2>/dev/null
  rmdir "$t" 2>/dev/null; return 0
}

# The host is macOS (BSD tools) or the manager VM (GNU tools). GNU `stat -f`
# describes the file system and does not fail, so choose once, not per call.
if stat -c %Y / >/dev/null 2>&1; then
  _mtime() { stat -c %Y "$1"; }
  _fsize() { stat -c %s "$1"; }
  # %W is 0 where the file system keeps no birth time; the mtime is next best.
  _btime() { local b; b="$(stat -c %W "$1")" || return 1; if [ "$b" -gt 0 ]; then echo "$b"; else stat -c %Y "$1"; fi; }
  _epoch_of() { date -u -d "$1" +%s; }
else
  _mtime() { stat -f %m "$1"; }
  _fsize() { stat -f %z "$1"; }
  _btime() { stat -f %B "$1"; }
  # BSD date wants no fraction, and an offset with no colon.
  _epoch_of() { date -j -f '%Y-%m-%dT%H:%M:%S%z' "$(printf '%s' "$1" | sed -E 's/\.[0-9]+//; s/Z$/+0000/; s/([+-][0-9]{2}):([0-9]{2})$/\1\2/')" +%s; }
fi
# Free space in whole GB on the file system holding <path>.
_free_gb() { df -Pk "${1:-/}" | awk 'NR==2 {print int($4 / 1048576)}'; }

# tart and packer may live in ~/bin.
export PATH="${HOME}/bin:${PATH}"
# Host git never runs a hook or fsmonitor command: a slot's tree and hooks are agent-written.
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null \
  GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false

readonly FXA_IMAGE_NAME="fxa-dev-base"  # the Packer-built golden image

readonly DEFAULT_VM_CPU=4
readonly DEFAULT_VM_MEMORY_MB=8192
readonly MIN_HOST_FREE_RAM_MB=4096

readonly VM_PREFIX="agent"  # VMs are named agent-<name>
readonly VM_SSH_USER="agent"
# Not readonly: the gce backend appends an IAP ProxyCommand. Through a proxy, ConnectTimeout also bounds the wait for the
# ssh banner, which an IAP tunnel can delay. ServerAlive stops a tunnel that dies mid-session from
# hanging the rsync and every pass behind it. A direct connection (the manager VM, on the private network) is fast,
# so it waits less; the margin is for a runner busy with an install, which answers slowly.
if [ "${FXA_GCE_SSH_DIRECT:-}" = 1 ]; then _ssh_ct=10 _ssh_alive=5; else _ssh_ct=30 _ssh_alive=10; fi
VM_SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=${FXA_SSH_CONNECT_TIMEOUT:-$_ssh_ct} -o ServerAliveInterval=${_ssh_alive} -o ServerAliveCountMax=3"
unset _ssh_ct _ssh_alive

# GCE backend. Project is required when FXA_VM_BACKEND=gce.
FXA_GCE_PROJECT="${FXA_GCE_PROJECT:-}"
FXA_GCE_ZONE="${FXA_GCE_ZONE:-us-central1-a}"
# Zones to try in order when the first is stocked out. All in one region, so
# the subnet and NAT serve every one. A runner remembers the zone it landed in.
FXA_GCE_ZONES="${FXA_GCE_ZONES:-us-central1-a us-central1-b us-central1-c us-central1-f}"
FXA_GCE_IMAGE="${FXA_GCE_IMAGE:-fxa-dev-base}"
# c4a, not n4a: n4a can be stocked out in every us-central1 zone. 16 GB: on 8 GB (c4a-highcpu-4) the stack plus
# functional tests swap and hit the OOM killer, and sshd drops the manager's connections.
FXA_GCE_MACHINE_TYPE="${FXA_GCE_MACHINE_TYPE:-c4a-standard-4}"
FXA_GCE_MACHINE_TYPE_FUNCTIONAL="${FXA_GCE_MACHINE_TYPE_FUNCTIONAL:-c4a-standard-4}"
# --android: the Android emulator needs KVM, which no Arm or Firecracker runner has. An x86
# type with nested virtualization, its own image (amd64, the SDK and a Fenix build), a bigger disk.
FXA_GCE_MACHINE_TYPE_ANDROID="${FXA_GCE_MACHINE_TYPE_ANDROID:-n2-standard-8}"
# The fallback has nested virtualization too.
FXA_GCE_MACHINE_FALLBACK_ANDROID="${FXA_GCE_MACHINE_FALLBACK_ANDROID-c3-standard-8}"
FXA_GCE_IMAGE_ANDROID="${FXA_GCE_IMAGE_ANDROID:-fxa-dev-android}"
FXA_GCE_DISK_GB_ANDROID="${FXA_GCE_DISK_GB_ANDROID:-150}"
# FXA_GCE_READY: the image families that keep one prepared boot disk, such as "fxa-dev-android fxa-dev-base". Empty: this
# controller makes none and deletes none. "none": it also deletes the free ones, to turn this off.
# A disk made ahead saves a launch about 20 s, and 70 s for Android. It bills all month: about $8.50 for 50 GB and $15 for Android's 150 GB.
FXA_GCE_READY="${FXA_GCE_READY:-}"
# The FxA Android team: an Android run on another team
# also gets its files, so it has the same context as that team.
FXA_ANDROID_TEAM="${FXA_ANDROID_TEAM:-fxa-android}"
# android_overlay <file>   The Android team's <file> for an Android run on another team, or nothing.
android_overlay() {
  [ "${FXA_ANDROID:-}" = 1 ] && [ "${PIPE_PROFILE:-fxa}" != "$FXA_ANDROID_TEAM" ] || return 0
  profile_file "$FXA_ANDROID_TEAM" "$1"
}
# Team records (data, never sourced), cached on this host. Each record's prompts go beside it.
FXA_TEAMS_DIR="${FXA_TEAMS_DIR:-${HOME}/.claude/state/teams}"
# profile_file <team> <file>   The team's own <file>: profiles/<team>/<file>, else its record's copy, else nothing.
profile_file() {
  local f="${SANDBOX_ROOT}/profiles/$1/$2"
  [ -f "$f" ] || f="${FXA_TEAMS_DIR}/$1/$2"
  [ -n "$1" ] && [ -f "$f" ] && printf '%s' "$f"
  return 0
}
# android_runner_env   The runner an Android run needs.
android_runner_env() {
  export FXA_ANDROID=1 FXA_GCE_MACHINE_TYPE="$FXA_GCE_MACHINE_TYPE_ANDROID" FXA_GCE_IMAGE="$FXA_GCE_IMAGE_ANDROID" \
    FXA_GCE_NESTED=1 FXA_GCE_MACHINE_FALLBACK="$FXA_GCE_MACHINE_FALLBACK_ANDROID" FXA_GCE_DISK_GB="$FXA_GCE_DISK_GB_ANDROID"
}
# --ios: a Firefox for iOS run. The agent and the FxA stack stay on a Linux runner; a Namespace macOS
# instance is the build and simulator device the runner drives over ssh.
# ios_runner_env   The runner an iOS run needs. The Linux side is the normal one.
ios_runner_env() {
  export FXA_IOS=1
}
FXA_GCE_NETWORK="${FXA_GCE_NETWORK:-fxa-sandbox}"
# The manager's service account. gcloud reads this variable
# on every call, ssh's IAP ProxyCommand included, so one export covers them all.
FXA_GCE_SERVICE_ACCOUNT="${FXA_GCE_SERVICE_ACCOUNT:-}"
[ -n "$FXA_GCE_SERVICE_ACCOUNT" ] && export CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT="$FXA_GCE_SERVICE_ACCOUNT"
# List price of one runner-hour.
FXA_GCE_HOURLY_USD="${FXA_GCE_HOURLY_USD:-0.18}"
# Always-on infrastructure at list prices. The manager VM sets its own in its .env.
FXA_MANAGER_HOURLY_USD="${FXA_MANAGER_HOURLY_USD:-0}"
# The Firecracker host's list price.
FXA_FC_HOURLY_USD="${FXA_FC_HOURLY_USD:-1.12}"
# Hard lifetime for a runner. GCE deletes it at this age, whatever the laptop is doing.
FXA_GCE_MAX_RUN_SECONDS="${FXA_GCE_MAX_RUN_SECONDS:-5400}"

readonly VM_SCREEN_SESSION="claude"

# Host config dirs; only specific files from them are copied into the VM.
readonly CLAUDE_HOME_DIR="${HOME}/.claude"
readonly CODEX_HOME_DIR="${CODEX_HOME:-${HOME}/.codex}"

readonly MOUNT_WORKSPACE="workspace"  # VirtioFS mount name for tart run --dir

SANDBOX_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly SANDBOX_ROOT
readonly LOG_DIR="${SANDBOX_ROOT}/logs"

readonly VM_BOOT_TIMEOUT=60  # seconds to wait for the VM to answer
