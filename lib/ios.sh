#!/bin/bash
# An iOS run (FXA_IOS=1): the agent and the FxA stack stay on the Linux runner; a Namespace macOS instance
# is its device (lib/namespace.sh). The host starts the Mac while the runner boots, prepares it with
# profiles/fxa-ios/mac-boot.sh, then gives the runner a key for that Mac only, the ios helper and its
# shims (templates/ios/ios), and an egress rule for the Mac's ssh host on port 22.
#   ios_boot_bg <runner>       start all of that in the background, right after the runner is created
#   ios_firewall_done <runner> the runner's egress firewall is up: the wiring may now add its rule
# The runner shows the result in /run/fxa-ios/ready or /run/fxa-ios/failed, as a profile boot does.

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/namespace.sh"

# The Xcode version Firefox iOS needs: its README's badge. FXA_IOS_XCODE overrides.
_ios_xcode_version() {
  local v="${FXA_IOS_XCODE:-}" readme="${1:-}"
  [ -n "$v" ] || v="$(sed -nE 's#.*badge/Xcode-([0-9][0-9.]*)-.*#\1#p' "$readme" 2>/dev/null | head -1)"
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] && printf '%s\n' "$v"
}

_ios_mac_ssh() {
  local name="$1"; shift
  ssh -i "${LOG_DIR}/${name}.ios-key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="${LOG_DIR}/${name}.ios-known" -o ConnectTimeout=20 -o LogLevel=ERROR "$(ns_endpoint "$name")" "$@"
}

# _ios_mac_up <runner> <xcode version>   Create the Mac and run mac-boot.sh there; writes <runner>.ios-env.
_ios_mac_up() {
  local name="$1" xc="$2" i="" out=""
  rm -f "${LOG_DIR}/${name}.ios-key" "${LOG_DIR}/${name}.ios-key.pub" "${LOG_DIR}/${name}.ios-known"
  ssh-keygen -q -t ed25519 -N '' -C "fxa-ios-${name}" -f "${LOG_DIR}/${name}.ios-key" || return 1
  ns_create "$name" "${LOG_DIR}/${name}.ios-key.pub" >/dev/null && ns_endpoint "$name" >/dev/null || return 1
  for i in $(seq 1 30); do _ios_mac_ssh "$name" true 2>/dev/null && break; sleep 10; done
  _ios_mac_ssh "$name" true || { echo "the Mac did not answer ssh"; return 1; }
  out="$(_ios_mac_ssh "$name" bash -s -- "$xc" "'$(cat "${LOG_DIR}/${name}.ios-key.pub")'" < "${SANDBOX_ROOT}/profiles/fxa-ios/mac-boot.sh" 2>&1)" \
    || { printf '%s\n' "$out" | grep -m1 FAILED || echo "mac-boot.sh failed"; return 1; }
  # Only the keys the runner's helper reads, each a plain value.
  printf '%s\n' "$out" | grep -E '^IOS_(MAC_USER|DEVELOPER_DIR|UDID|REMOTE_ROOT|INNER_PORT)=[A-Za-z0-9/._ -]+$' > "${LOG_DIR}/${name}.ios-env"
  [ "$(wc -l < "${LOG_DIR}/${name}.ios-env")" -eq 5 ] || { echo "mac-boot.sh printed no settings"; return 1; }
  [ "${FXA_IOS_MAC_EGRESS:-1}" = 0 ] && return 0
  # The agent gets a shell on the Mac, so the Mac gets an egress allowlist too (fails closed).
  out="$(_ios_mac_ssh "$name" bash -s -- "'$(_ios_mac_allow)'" < "${SANDBOX_ROOT}/profiles/fxa-ios/mac-egress.sh" 2>&1)" \
    || { printf '%s\n' "$out" | grep -m1 FAILED || echo "mac-egress.sh failed"; return 1; }
}

# What the Mac may reach: the build's package hosts, the pairing channel server and GitHub's ranges, not the runner's model or Jira hosts.
FXA_IOS_MAC_HOSTS="${FXA_IOS_MAC_HOSTS:-github.com api.github.com codeload.github.com objects.githubusercontent.com raw.githubusercontent.com registry.npmjs.org registry.yarnpkg.com channelserver.services.mozilla.com firefox-ci-tc.services.mozilla.com firefoxci.taskcluster-artifacts.net archive.mozilla.org pypi.org files.pythonhosted.org}"
_ios_mac_allow() {
  local cidrs="${FXA_EGRESS_CIDRS:-}"
  declare -F _github_meta_cidrs >/dev/null && cidrs="$cidrs $(_github_meta_cidrs)"
  printf '%s' "$FXA_IOS_MAC_HOSTS $cidrs" | tr -s ' \n' ' ' | sed 's/^ //; s/ $//'
}

# _ios_runner_wire <runner>   Give the runner its Mac: key, settings, helper, shims, and the egress rule.
_ios_runner_wire() {
  local name="$1" host="" ips="" key="" env="" tool=""
  host="$(ns_endpoint "$name")" || return 1
  ips="$(getent ahostsv4 "${host#*@}" 2>/dev/null | awk '{print $1}' | sort -u | grep -E '^[0-9.]+$' | tr '\n' ' ')"
  [ -n "$ips" ] || { echo "no address for ${host#*@}"; return 1; }
  key="$(base64 < "${LOG_DIR}/${name}.ios-key" | tr -d '\n')"
  env="$(printf 'IOS_ENDPOINT=%s\nIOS_KEY=/home/agent/.ssh/fxa-ios\nIOS_LOCAL_ROOT=%s\n' "$host" "${FXA_IOS_LOCAL_ROOT:-/home/agent/firefox-ios}"; cat "${LOG_DIR}/${name}.ios-env")"
  env="$(printf '%s\n' "$env" | base64 | tr -d '\n')"
  tool="$(base64 < "${SANDBOX_ROOT}/templates/ios/ios" | tr -d '\n')"
  vm_exec "$name" sudo bash -c "set -e
    install -d -m 700 -o agent -g agent /home/agent/.ssh
    echo '$key' | base64 -d > /home/agent/.ssh/fxa-ios; chown agent:agent /home/agent/.ssh/fxa-ios; chmod 600 /home/agent/.ssh/fxa-ios
    echo '$env' | base64 -d > /etc/fxa-ios.env; chmod 644 /etc/fxa-ios.env
    echo '$tool' | base64 -d > /usr/local/bin/ios; chmod 755 /usr/local/bin/ios
    ln -sf /usr/local/bin/ios /usr/local/bin/xcrun; ln -sf /usr/local/bin/ios /usr/local/bin/xcodebuild
    install -d /usr/libexec; ln -sf /usr/local/bin/ios /usr/libexec/PlistBuddy
    # The agent's DNS answers only for the allowlist, so the Mac's ssh host gets a fixed address.
    sed -i '/ ${host#*@}\$/d' /etc/hosts; echo '${ips%% *} ${host#*@}' >> /etc/hosts
    # The Mac's ssh host on port 22, for the agent user only: ahead of the allowlist's REJECT.
    for ip in $ips; do iptables -C OUTPUT -m owner --uid-owner agent -d \$ip -p tcp --dport 22 -j ACCEPT 2>/dev/null \
      || iptables -I OUTPUT 1 -m owner --uid-owner agent -d \$ip -p tcp --dport 22 -j ACCEPT; done
    sudo -u agent -H ios up" || return 1
}

# _ios_mark <runner> ready|failed <text>   The runner's status file, which ios-verify and the agent read.
_ios_mark() {
  local t=""; t="$(printf '%s' "$3" | tr -cd 'A-Za-z0-9 .,:;()/_=-' | cut -c1-300 | base64 | tr -d '\n')"
  vm_exec "$1" sudo bash -c "install -d -m 755 /run/fxa-ios; rm -f /run/fxa-ios/ready /run/fxa-ios/failed; echo '$t' | base64 -d > /run/fxa-ios/$2; chmod 644 /run/fxa-ios/$2" || true
}

# The content server's pairing settings go in before the stack starts (fxa-start inherits them): v2, and the
# URL scheme of a local Firefox iOS build, whose version the server must not refuse.
ios_firewall_done() {
  [ "${FXA_IOS:-}" = 1 ] || return 0
  vm_exec "$1" sudo bash -c "grep -q '^export PAIRING_VERSION=2 PAIRING_IOS' /etc/agent-env.sh \
    || echo 'export PAIRING_VERSION=2 PAIRING_IOS_URL_SCHEME=fennec PAIRING_V2_MIN_VERSION_IOS=0' >> /etc/agent-env.sh" \
    || echo "WARN: the pairing settings did not reach the runner; the iOS pairing spec will fail" >&2
  touch "${LOG_DIR}/$1.fw-ok"
}

# ios_boot_bg <runner>   Detached: the Mac's create takes minutes, and the runner boots meanwhile.
ios_boot_bg() {
  [ "${FXA_IOS:-}" = 1 ] || return 0
  local name="$1" xc="" log="${LOG_DIR}/$1.ios.log"
  xc="$(_ios_xcode_version "${FXA_IOS_README:-}")" || xc="${FXA_IOS_XCODE_DEFAULT:-27.1}"
  rm -f "${LOG_DIR}/${name}.fw-ok"
  (
    t0=$(date +%s); err=""
    echo "$(date -u +%T) starting the Mac (Xcode ${xc})"
    if ! err="$(_ios_mac_up "$name" "$xc" 2>&1)"; then
      echo "$(date -u +%T) FAILED: $err"
      for _ in $(seq 1 90); do [ -f "${LOG_DIR}/${name}.fw-ok" ] && break; sleep 10; done
      _ios_mark "$name" failed "the Mac did not start: $err"; ns_destroy "$name"; exit 1
    fi
    echo "$(date -u +%T) Mac ready after $(( $(date +%s) - t0 ))s; waiting for the runner's firewall"
    for _ in $(seq 1 90); do [ -f "${LOG_DIR}/${name}.fw-ok" ] && break; sleep 10; done
    if err="$(_ios_runner_wire "$name" 2>&1)"; then
      _ios_mark "$name" ready "ready after $(( $(date +%s) - t0 ))s"; echo "$(date -u +%T) runner wired"
    else
      echo "$(date -u +%T) FAILED wiring: $err"; _ios_mark "$name" failed "the runner could not reach its Mac: $err"
    fi
  ) > "$log" 2>&1 < /dev/null &
  disown 2>/dev/null || true
}

# ios_runner_gone <runner>   The runner is deleted: destroy its Mac and forget its key.
ios_runner_gone() {
  [ -f "${LOG_DIR}/$1.ns" ] || return 0
  ns_destroy "$1" || true
  rm -f "${LOG_DIR}/$1.ios-key" "${LOG_DIR}/$1.ios-key.pub" "${LOG_DIR}/$1.ios-known" "${LOG_DIR}/$1.ios-env" "${LOG_DIR}/$1.ios-conf" "${LOG_DIR}/$1.fw-ok"
}
