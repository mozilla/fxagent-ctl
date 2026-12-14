#!/bin/bash
# Runs once on an iOS run's Mac (a Namespace macOS instance), as its login user, sent by the host over ssh:
#   ssh <mac> bash -s -- <xcode version> '<runner public key>' < mac-boot.sh
# Picks the Xcode Firefox iOS needs, starts a loopback sshd that takes remote forwards (Namespace's own ssh
# endpoint refuses them), and boots one iPhone simulator. Prints KEY=VALUE lines for the runner's /etc/fxa-ios.env.
set -uo pipefail
want="${1:?the Xcode version Firefox iOS needs, such as 27.1}"
[[ "$want" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "FAILED: bad Xcode version '$want'" >&2; exit 1; }
pub="${2:-}"
[[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] || { echo "FAILED: the second argument is not an ed25519 public key" >&2; exit 1; }
command -v jq >/dev/null || { echo "FAILED: no jq on this image" >&2; exit 1; }
command -v tmux >/dev/null || { echo "FAILED: no tmux on this image (ios record needs it)" >&2; exit 1; }
PORT=2222 D="$HOME/.fxa-ios"
mkdir -p "$D" && chmod 700 "$D"

# Xcode: the image keeps several as /Applications/Xcode_<version>.app; the default may be another one.
x=""
for c in "/Applications/Xcode_${want}.app" "/Applications/Xcode-${want}.app" /Applications/Xcode_"${want}".*.app; do
  [ -d "$c/Contents/Developer" ] && { x="$c/Contents/Developer"; break; }
done
[ -n "$x" ] || { echo "FAILED: no Xcode ${want} on this image: $(ls -d /Applications/Xcode* 2>/dev/null | tr '\n' ' ')" >&2; exit 1; }
export DEVELOPER_DIR="$x"
# No pipe into head: with pipefail, its early exit makes xcodebuild fail with SIGPIPE.
v="$(xcodebuild -version 2>&1)"; [[ "$v" == "Xcode ${want}"* ]] || { echo "FAILED: $x is not Xcode ${want}: ${v%%$'\n'*}" >&2; exit 1; }

# The loopback sshd: the runner's ssh reaches it through a local forward over Namespace's endpoint, and
# its own -R puts the runner's FxA stack on this Mac's localhost. Only the run's key, only loopback.
[ -f "$D/host_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$D/host_ed25519"
printf '%s\n' "$pub" > "$D/authorized_keys"; chmod 600 "$D/authorized_keys"
cat > "$D/sshd_config" <<EOF
ListenAddress 127.0.0.1:${PORT}
HostKey ${D}/host_ed25519
PidFile ${D}/sshd.pid
AuthorizedKeysFile ${D}/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitRootLogin no
AllowTcpForwarding yes
GatewayPorts no
X11Forwarding no
StrictModes no
Subsystem sftp internal-sftp
EOF
if ! nc -z 127.0.0.1 "$PORT" 2>/dev/null; then
  /usr/sbin/sshd -f "$D/sshd_config" -E "$D/sshd.log" || { echo "FAILED: the loopback sshd did not start: $(tail -3 "$D/sshd.log")" >&2; exit 1; }
fi
for _ in 1 2 3 4 5 6 7 8 9 10; do nc -z 127.0.0.1 "$PORT" 2>/dev/null && break; sleep 1; done
nc -z 127.0.0.1 "$PORT" 2>/dev/null || { echo "FAILED: nothing listens on 127.0.0.1:${PORT}" >&2; exit 1; }

# One iPhone on the newest iOS runtime that has a standard iPhone. (iOS 27.1 offered only the iPhone Duo.)
udid="$(xcrun simctl list devices -j | jq -r '.devices | to_entries[] | .value[] | select(.name == "fxa-iphone") | .udid' | head -1)"
if [ -z "$udid" ]; then
  for rt in $(xcrun simctl list runtimes -j | jq -r '.runtimes[] | select(.platform == "iOS" and .isAvailable) | .identifier' | sort -rV); do
    for dt in $(xcrun simctl list runtimes -j | jq -r --arg r "$rt" '.runtimes[] | select(.identifier == $r) | .supportedDeviceTypes[]? | select(.productFamily == "iPhone") | .identifier' | grep -v -i duo | sort -rV); do
      udid="$(xcrun simctl create fxa-iphone "$dt" "$rt" 2>/dev/null)" && break 2
    done
  done
fi
[ -n "$udid" ] || { echo "FAILED: could not create an iPhone simulator" >&2; exit 1; }
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b > /dev/null 2>&1 || { echo "FAILED: simulator $udid did not boot" >&2; exit 1; }

echo "IOS_MAC_USER=$(id -un)"
echo "IOS_DEVELOPER_DIR=$x"
echo "IOS_UDID=$udid"
echo "IOS_REMOTE_ROOT=$HOME/firefox-ios"
echo "IOS_INNER_PORT=$PORT"
