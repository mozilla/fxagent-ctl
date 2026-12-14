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
export FXA_IOS_CONF="$tmp/fxa-ios.env"; cp "$here/../templates/ios/ios" "$tmp/bin/ios"; chmod +x "$tmp/bin/ios"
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
# ios build, with the Mac's tools faked: the simulator is off while Xcode builds, and on again after a pass or a fail.
printf '#!/bin/bash\nexit 0\n' > "$tmp/bin/rsync"; chmod +x "$tmp/bin/rsync"
sc="$tmp/tree/firefox-ios/Client.xcodeproj/xcshareddata/xcschemes"; mkdir -p "$sc"
cat > "$sc/Fennec.xcscheme" <<'EOF'
<BuildActionEntry buildForTesting = "YES" buildForRunning = "YES">Client</BuildActionEntry>
<BuildActionEntry buildForTesting = "YES" buildForRunning = "NO">ClientTests</BuildActionEntry>
<TestPlanReference reference = "UnitTest.xctestplan"></TestPlanReference>
<TestPlanReference reference = "SyncIntegrationTestPlan.xctestplan"></TestPlanReference>
<TestableReference><B BlueprintName = "ClientTests"></B></TestableReference>
<TestableReference><B BlueprintName = "XCUITests"></B></TestableReference>
EOF
eval "$(sed -n '/^pairing_scheme() {/,/^}/p; /^SCHEMES=/p' "$here/../templates/ios/ios")"
check "the pairing scheme keeps the app, the sync test plan and XCUITests only" \
  'YES Client|NO ClientTests|SyncIntegrationTestPlan.xctestplan|XCUITests' \
  "$(IOS_LOCAL_ROOT="$tmp/tree" pairing_scheme | sed -n 's/.*Testing = "\([A-Z]*\)".*>\(.*\)<\/Build.*/\1 \2/p; s/.*reference = "\(.*\)".*/\1/p; s/.*BlueprintName = "\(.*\)".*/\1/p' | paste -sd'|' -)"
sed "s#^IOS_LOCAL_ROOT=.*#IOS_LOCAL_ROOT=$tmp/tree#" "$tmp/fxa-ios.env" > "$tmp/build.env"
: > "$tmp/remote"; FXA_IOS_CONF="$tmp/build.env" PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp" ios build >/dev/null 2>&1
mkdir -p "$tmp/fakemac"; printf '#!/bin/bash\necho "simulator $2" >> "%s"\n' "$tmp/order" > "$tmp/fakemac/xcrun"
printf '#!/bin/bash\necho "build $5" >> "%s"\ncase " $GOOD " in *" $5 "*) exit 0 ;; esac; exit 65\n' "$tmp/order" > "$tmp/fakemac/xcodebuild"; chmod +x "$tmp/fakemac/"*
b() { : > "$tmp/order"; printf 'exit %s\n' "$1" > "$tmp/fakemac/bootstrap.sh"
  sed -n "/trap 'xcrun/,\$p" "$tmp/remote" | sed "s#.*&& trap#trap#; s#/tmp/fxa-ios#$tmp/fxa-ios#g" > "$tmp/build.sh"
  ( cd "$tmp/fakemac" && GOOD="$2" PATH="$tmp/fakemac:$PATH" bash "$tmp/build.sh" >/dev/null 2>&1; echo "rc=$?" >> "$tmp/order" ); paste -sd'|' "$tmp/order"; }
check "ios build turns the simulator off, builds, and boots it" "simulator shutdown|build FennecPairing|simulator bootstatus|rc=0" "$(b 0 'FennecPairing Fennec')"
check "Fennec's own scheme is the fallback" "simulator shutdown|build FennecPairing|build Fennec|simulator bootstatus|rc=0" "$(b 0 Fennec)"
check "a failed build boots the simulator too, and stays a failure" "simulator shutdown|build FennecPairing|build Fennec|simulator bootstatus|rc=65" "$(b 0 '')"
check "so does a failed bootstrap" "simulator shutdown|simulator bootstatus|rc=1" "$(b 1 '')"
# The Mac's allowlist: the package hosts and the CIDRs, no model host; mac-egress.sh refuses a bad entry.
check "the Mac's allowlist has the build hosts and ranges" "github.com registry.npmjs.org 10.0.0.0/8" \
  "$(FXA_IOS_MAC_HOSTS='github.com registry.npmjs.org' FXA_EGRESS_CIDRS='10.0.0.0/8' _ios_mac_allow)"
check "the Mac reaches the pairing channel server" 1 "$(_ios_mac_allow | grep -c 'channelserver.services.mozilla.com')"
check "no model host on the Mac" 0 "$(_ios_mac_allow | grep -c anthropic)"
mkdir -p "$tmp/macbin"; printf '#!/bin/bash\nexit 0\n' > "$tmp/macbin/sudo"; chmod +x "$tmp/macbin/sudo"
check "mac-egress.sh refuses a bad entry" 1 "$(HOME="$tmp" PATH="$tmp/macbin:$PATH" bash "$here/../profiles/fxa-ios/mac-egress.sh" 'a;b' 2>&1 | grep -c 'bad allowlist entry')"

# mac-egress.sh with a fake Mac: it takes sudo away last, and fails closed when a step does not take.
cat > "$tmp/macbin/sudo" <<'EOF'
#!/bin/bash
# $MAC is the fake Mac's state folder: dropped = the sudo rule is in, pfoff and nodrop = the faults.
[ -f "$MAC/dropped" ] && exit 1
[ "$1" = -n ] && shift
echo "$*" >> "$MAC/root"
case "$1 $2" in
  "pfctl -s") [ -f "$MAC/pfoff" ] && echo "Status: Disabled" || echo "Status: Enabled for 0 days"; exit 0 ;;
  install*) [ -f "$MAC/nodrop" ] || cp "${@: -2:1}" "$MAC/dropped"; exit 0 ;;
  umount*) [ -f "$MAC/busy" ] && exit 1; rm -f "$MAC/gd/guestdata.json"; exit 0 ;;
  rmdir*|touch*) "$@" ;;
esac
EOF
printf '#!/bin/bash\necho "ip_address: 1.2.3.4"\n' > "$tmp/macbin/dscacheutil"
printf '#!/bin/bash\necho "  nameserver[0] : 10.0.0.98"\n' > "$tmp/macbin/scutil"
printf '#!/bin/bash\necho "    gateway: 10.0.0.1"\n' > "$tmp/macbin/route"
printf '#!/bin/bash\n[[ "$*" != *example.com* ]]\n' > "$tmp/macbin/curl"
printf '#!/bin/bash\n[ "$1" = -un ] && echo runner || echo 501\n' > "$tmp/macbin/id"
printf '#!/bin/bash\necho "root /sbin/launchd"; [ -f "$MAC/rootprog" ] && echo "root $MAC/rootprog"; echo "runner $MAC/mine"\n' > "$tmp/macbin/ps"
chmod +x "$tmp"/macbin/*
egress() { # [fault]
  rm -rf "$tmp/mac"; mkdir -p "$tmp/mac/gd"; touch "$tmp/mac/gd/guestdata.json"; [ -z "${1:-}" ] || touch "$tmp/mac/$1"
  FXA_IOS_GUESTDATA="$tmp/mac/gd" MAC="$tmp/mac" HOME="$tmp/mac" PATH="$tmp/macbin:$PATH" bash "$here/../profiles/fxa-ios/mac-egress.sh" 'github.com 10.0.0.0/8' 2>&1; echo "rc=$?"
}
check "the Mac's egress ends with no sudo" "IOS_MAC_EGRESS=allowlist rc=0" "$(egress | tr '\n' ' ' | sed 's/ $//')"
check "the guest data disk is gone, with a file in its place" file "$([ -f "$tmp/mac/gd" ] && echo file)"
check "a guest data disk that stays is a failure" "FAILED: could not take away $tmp/mac/gd rc=1" "$(egress busy | tr '\n' ' ' | sed 's/ $//')"
egress >/dev/null
check "the sudo rule denies the login user everything" "runner ALL=(ALL:ALL) !ALL" "$(cat "$tmp/mac/dropped")"
check "the sudo rule goes in last, after pf is seen enabled" "pfctl -s info|umount|rmdir|touch|visudo|install" \
  "$(tail -6 "$tmp/mac/root" | sed -E 's/^(umount|rmdir|touch|visudo|install) .*/\1/' | paste -sd'|' -)"
check "a root program that the user can replace is a failure" "FAILED: runner can replace root's $tmp/mac/rootprog rc=1" \
  "$(egress rootprog | tr '\n' ' ' | sed 's/ $//')"
check "sudo that still works is a failure" "FAILED: runner still has sudo rc=1" "$(egress nodrop | tr '\n' ' ' | sed 's/ $//')"
check "pf that is not enabled is a failure" "FAILED: pf is not enabled rc=1" "$(egress pfoff | tr '\n' ' ' | sed 's/ $//')"
eval "$(sed -n '/^_wait() {/p' "$here/../skills/ios-verify/verify.sh")"
: > "$tmp/tries"; _late() { echo x >> "$tmp/tries"; [ "$(wc -l < "$tmp/tries")" -ge 3 ]; }
check "ios-verify waits for a stack that still starts, and gives up in the end" "0 3 1" \
  "$(sleep() { :; }; _wait _late; echo "$? $(wc -l < "$tmp/tries" | tr -d ' ')") $(sleep() { :; }; IOS_VERIFY_TRIES=2 _wait false; echo $?)"
# The known hand-off failure passes; the same log with any other difference does not.
eval "$(sed -n '/^KNOWN_HANDOFF_UTM=/p; /^_known_handoff_utm() {/,/^}/p' "$here/../skills/ios-verify/verify.sh")"
L='fennec://open-url?url=http%3A%2F%2Flocalhost%3A3030%2Fpair'
cat > "$tmp/known" <<EOF
  ✓  1 [local] › v2 › authority mints v2 QR and the iOS supplicant completes pairing from a deep link (49.8s)
  ✘  2 [local] › v2 › authority mints v2 QR and the page's own hand-off link completes pairing (12.5s)
    Error: expect(received).toBe(expected) // Object.is equality
    Expected: "$L%3Futm_content%3DDTM_SYNC_PAIR_V2%23channel_id%3Dk"
    Received: "$L%23channel_id%3Dk"
  1 failed
  1 passed (1.4m)
EOF
k() { sed "$1" "$tmp/known" > "$tmp/k"; _known_handoff_utm "${2:-1}" "$tmp/k" && echo known || echo fail; }
check "the missing utm_content alone is a known issue" known "$(k '')"
check "another link difference, scheme or error, a failed deep link, or a timeout is a FAIL" "fail fail fail fail fail" \
  "$(k '/Received/s/Dk"/Dz"/') $(k '/Received/s/fennec:/firefox:/') $(k '/Error:/a\
    Error: Pairing modal did not close') $(k '1s/✓/✘/') $(k '' 124)"
check "the switch turns the known issue back into a FAIL" fail "$(KNOWN_HANDOFF_UTM=0; k '')"
check "no sudo in the helper or the verify script" 0 "$(cat "$here/../templates/ios/ios" "$here/../skills/ios-verify/verify.sh" | grep -cw sudo)"

# The stack's pairing settings reach the runner before the wiring may start, and only for an iOS run.
vm_exec() { echo "$*" >> "$tmp/fwd"; }
LOG_DIR="$tmp" FXA_IOS="" ios_firewall_done plain; check "another run gets no pairing settings" "no" "$([ -e "$tmp/fwd" ] && echo yes || echo no)"
LOG_DIR="$tmp" FXA_IOS=1 ios_firewall_done r9; check "an iOS run gets the pairing settings" "1 yes" "$(grep -c 'PAIRING_IOS_URL_SCHEME=fennec' "$tmp/fwd") $([ -e "$tmp/r9.fw-ok" ] && echo yes)"
check "an iOS run is not a Firecracker slot" "1 0" "$(pat='/^_fc_owns() {/,/^}/p'; eval "$(sed -n "$pat" "$here/vm-firecracker.sh")"; LOG_DIR="$tmp"; FXA_IOS=1 _fc_owns agent-x; a=$?; FXA_IOS="" _fc_owns agent-x; echo "$a $?")"
exit "$fail"
