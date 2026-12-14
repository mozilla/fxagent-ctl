#!/bin/bash
# Runs on an iOS run's Mac after mac-boot.sh, sent by the host over ssh:
#   ssh <mac> bash -s -- '<host or CIDR> ...' < mac-egress.sh
# The agent has a shell on this Mac (ios run), so the Mac gets the runner's kind of egress allowlist:
# outbound only to the listed hosts and ranges and the Mac's own resolvers. Inbound connections and their
# replies still pass, so the run's ssh keeps working. Loopback is untouched (the FxA ports arrive there).
# Its last step takes sudo from the login user, which the agent uses: with sudo it could unload pf.
set -uo pipefail
allow="${1:?the allowed hosts and CIDRs, space separated}"
D="$HOME/.fxa-ios"; mkdir -p "$D"
sudo -n true 2>/dev/null || { echo "FAILED: no passwordless sudo for pf" >&2; exit 1; }

ips=""
for a in $allow; do
  if [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$ ]]; then ips="$ips $a"; continue; fi
  [[ "$a" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "FAILED: bad allowlist entry '$a'" >&2; exit 1; }
  ips="$ips $(dscacheutil -q host -a name "$a" 2>/dev/null | awk '/^ip_address:/ {print $2}' | grep -E '^[0-9.]+$' | tr '\n' ' ')"
done
[ -n "${ips// /}" ] || { echo "FAILED: no allowlist address resolved" >&2; exit 1; }
dns="$(scutil --dns 2>/dev/null | awk '/nameserver\[[0-9]+\]/ {print $3}' | grep -E '^[0-9.]+$' | sort -u | tr '\n' ' ')"

# Namespace's guest agent serves the ssh sessions, and its links to the VM's gateway are open before the
# rules load. So the gateway passes with no state: without this, the load cuts this very session.
gw="$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2}')"
[[ "$gw" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "FAILED: no default gateway" >&2; exit 1; }

{
  echo "table <fxa_allow> persist { $(printf '%s\n' $ips | sort -u | tr '\n' ' ') }"
  [ -n "$dns" ] && echo "table <fxa_dns> persist { $dns }"
  echo "set skip on lo0"
  echo "block drop out all"
  echo "block drop out inet6 all"
  echo "pass in all keep state"
  echo "pass in quick proto tcp from $gw to any flags any no state"
  echo "pass out quick proto tcp from any to $gw flags any no state"
  [ -n "$dns" ] && echo "pass out proto { udp tcp } to <fxa_dns> port 53 keep state"
  echo "pass out proto tcp to <fxa_allow> keep state"
} > "$D/pf.conf"

sudo pfctl -nf "$D/pf.conf" 2>"$D/pf.err" || { echo "FAILED: pf rejected the rules: $(tail -2 "$D/pf.err")" >&2; exit 1; }
sudo pfctl -f "$D/pf.conf" 2>>"$D/pf.err" || { echo "FAILED: pf did not load the rules" >&2; exit 1; }
sudo pfctl -e 2>/dev/null || true
# Prove it both ways: an allowed host answers, another does not.
curl -s -o /dev/null --max-time 10 https://github.com/ || { echo "FAILED: github.com unreachable after the allowlist" >&2; exit 1; }
if curl -s -o /dev/null --max-time 5 https://example.com/; then echo "FAILED: example.com still reachable" >&2; exit 1; fi

me="$(id -un)"
[[ "$me" =~ ^[a-z_][a-z0-9_-]*$ ]] && [ "$me" != root ] || { echo "FAILED: cannot take sudo from user '$me'" >&2; exit 1; }
info="$(sudo pfctl -s info 2>/dev/null)"
[[ "$info" == *"Status: Enabled"* ]] || { echo "FAILED: pf is not enabled" >&2; exit 1; }

# Any user can read Namespace's guest data disk, which holds the agent's private key, and only root can
# mount it. launchd starts the agent from that path, so a root file stays there: no user image can mount on it.
G="${FXA_IOS_GUESTDATA:-/Volumes/guestdata}"
if [ -d "$G" ]; then
  sudo umount "$G" || sudo umount -f "$G"
  sudo rmdir "$G" 2>/dev/null
  sudo touch "$G" && [ -f "$G" ] || { echo "FAILED: could not take away $G" >&2; exit 1; }
fi
# The last match in sudoers wins, so this file overrides every grant before it, with or without a password.
echo "$me ALL=(ALL:ALL) !ALL" > "$D/sudoers"
sudo visudo -cf "$D/sudoers" >/dev/null 2>&1 || { echo "FAILED: visudo refused the sudo rule" >&2; exit 1; }
sudo install -m 440 -o root -g wheel "$D/sudoers" /etc/sudoers.d/zzzz-fxa-ios || { echo "FAILED: the sudo rule did not install" >&2; exit 1; }
if sudo -n true 2>/dev/null; then echo "FAILED: $me still has sudo" >&2; exit 1; fi
# A root program that the user can replace gives root back. Try it, and change nothing: Namespace's own
# programs show as the user's, but they come from a host share that refuses each write.
refused='Permission denied|Operation not permitted|Read-only file system'
for p in $(ps -axo user=,comm= | awk '$1 == "root" && $2 ~ /^\// {print $2}' | sort -u); do
  [ -f "$p" ] || continue
  e="$( { : >> "$p"; } 2>&1 )" && e=opened
  if t="$(mktemp "$(dirname "$p")/.fxa.XXXXXX" 2>/dev/null)"; then rm -f "$t"; e=opened; fi
  [[ "$e" =~ $refused ]] || { echo "FAILED: $me can replace root's $p" >&2; exit 1; }
done
echo "IOS_MAC_EGRESS=allowlist"
