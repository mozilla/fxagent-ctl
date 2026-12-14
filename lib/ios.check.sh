#!/usr/bin/env bash
# Offline check of the iOS run's host side and the runner's ios helper, with ssh and the backend faked:
# the Xcode version comes from Firefox iOS's README, a runner's delete destroys its Mac, gc spares a
# live runner's Mac, and the shims send the tree's paths to the Mac's copy.
#   bash lib/ios.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
LOG_DIR="$tmp/logs"; mkdir -p "$LOG_DIR"; SANDBOX_ROOT="$here/.."
# shellcheck source=/dev/null
source "$here/ios.sh"

printf 'Xcode badge: https://img.shields.io/badge/Xcode-27.1-blue?logo=Xcode\n' > "$tmp/README.md"
check "the Xcode version comes from the README badge" 27.1 "$(_ios_xcode_version "$tmp/README.md")"
check "FXA_IOS_XCODE overrides it" 27.2 "$(FXA_IOS_XCODE=27.2 _ios_xcode_version "$tmp/README.md")"
check "no badge, no version" 1 "$(_ios_xcode_version /dev/null >/dev/null; echo $?)"
check "only an iOS run starts a Mac" "" "$(FXA_IOS='' ios_boot_bg agent-x; ls "$LOG_DIR")"

# The backend wrap: delete destroys the Mac; gc destroys only Macs of runners with no .meta.
gone="$tmp/gone"; : > "$gone"
vm_delete() { echo "backend delete $1" >> "$gone"; }
vm_gc() { :; }
ns_destroy() { echo "destroy $1" >> "$gone"; rm -f "$LOG_DIR/$1.ns"; }
ns_gc() { echo "gc live:$*" >> "$gone"; }
# shellcheck source=/dev/null
eval "$(sed -n '/^_vm_ios_wrap() {/,/^}/p' "$here/vm.sh")"
_vm_ios_wrap
printf 'macid1\nssh.x.namespace.so\n' > "$LOG_DIR/agent-a.ns"; : > "$LOG_DIR/agent-a.ios-key"
vm_delete agent-a
check "a runner's delete runs the backend's, then destroys its Mac" "backend delete agent-a|destroy agent-a" "$(paste -sd'|' "$gone")"
check "and forgets its key" no "$([ -f "$LOG_DIR/agent-a.ios-key" ] && echo yes || echo no)"
: > "$gone"; : > "$LOG_DIR/agent-b.meta"; printf 'macid2\n' > "$LOG_DIR/agent-c.ns"
vm_gc
check "gc passes the live runners" "gc live:agent-b" "$(cat "$gone")"
check "a second wrap is a no-op" 0 "$(_vm_ios_wrap; echo $?)"

# The runner's helper: a fake ssh records the remote command.
mkdir -p "$tmp/bin" "$tmp/etc"
cat > "$tmp/bin/ssh" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in -O) exit 0 ;; esac; done
echo "\${@: -1}" >> "$tmp/remote"
EOF
chmod +x "$tmp/bin/ssh"
cat > "$tmp/fxa-ios.env" <<EOF
IOS_ENDPOINT=macid1@ssh.x.namespace.so
IOS_KEY=$tmp/key
IOS_MAC_USER=runner
IOS_LOCAL_ROOT=/home/agent/firefox-ios
IOS_REMOTE_ROOT=/Users/runner/firefox-ios
IOS_UDID=ABC-123
IOS_DEVELOPER_DIR=/Applications/Xcode_27.1.app/Contents/Developer
EOF
sed "s#^CONF=/etc/fxa-ios.env#CONF=$tmp/fxa-ios.env#" "$here/../templates/ios/ios" > "$tmp/bin/ios"; chmod +x "$tmp/bin/ios"
ln -s ios "$tmp/bin/xcodebuild"; ln -s ios "$tmp/bin/xcrun"; ln -s ios "$tmp/bin/PlistBuddy"
: > "$tmp/remote"; touch "$tmp/sock"
PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp" xcodebuild test-without-building -xctestrun /home/agent/firefox-ios/build/dd/Build/Products/a.xctestrun >/dev/null
last="$(tail -1 "$tmp/remote")"
check "xcodebuild runs on the Mac with the chosen Xcode" 1 "$(grep -c "export DEVELOPER_DIR='/Applications/Xcode_27.1.app/Contents/Developer'" <<< "$last")"
check "the tree's path becomes the Mac's" 1 "$(grep -c 'xcodebuild test-without-building -xctestrun /Users/runner/firefox-ios/build/dd/Build/Products/a.xctestrun' <<< "$last")"
PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp" PlistBuddy -c 'Add :X string "a b"' /home/agent/firefox-ios/x.xctestrun >/dev/null
check "PlistBuddy keeps its argument whole" 1 "$(tail -1 "$tmp/remote" | grep -c '/usr/libexec/PlistBuddy -c Add\\ :X\\ string\\ \\"a\\ b\\" /Users/runner/firefox-ios/x.xctestrun')"
PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp" xcrun simctl terminate ABC-123 org.mozilla.ios.Fennec >/dev/null
check "xcrun simctl passes through" 1 "$(tail -1 "$tmp/remote" | grep -c 'xcrun simctl terminate ABC-123 org.mozilla.ios.Fennec')"
# The Mac's allowlist: the package hosts and the CIDRs, no model host; mac-egress.sh refuses a bad entry.
check "the Mac's allowlist has the build hosts and ranges" "github.com registry.npmjs.org 10.0.0.0/8" \
  "$(FXA_IOS_MAC_HOSTS='github.com registry.npmjs.org' FXA_EGRESS_CIDRS='10.0.0.0/8' _ios_mac_allow)"
check "no model host on the Mac" 0 "$(_ios_mac_allow | grep -c anthropic)"
mkdir -p "$tmp/macbin"; printf '#!/bin/bash\nexit 0\n' > "$tmp/macbin/sudo"; chmod +x "$tmp/macbin/sudo"
check "mac-egress.sh refuses a bad entry" 1 "$(HOME="$tmp" PATH="$tmp/macbin:$PATH" bash "$here/../profiles/fxa-ios/mac-egress.sh" 'a;b' 2>&1 | grep -c 'bad allowlist entry')"
exit "$fail"
