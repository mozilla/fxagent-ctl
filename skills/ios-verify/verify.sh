#!/bin/bash
# ios-verify: run the FxA iOS pairing spec across the FxA stack on this runner, desktop Nightly here and
# Firefox iOS in the simulator on the run's Mac; save the simulator's screen and print a verdict.
#   verify.sh [--build] [--record] [-g <title grep>]
set -uo pipefail
source /etc/agent-env.sh 2>/dev/null || true
build="" record="" grep_t=""
while [ $# -gt 0 ]; do
  case "$1" in
    --build) build=1; shift ;;
    --record) record=1; shift ;;
    -g) grep_t="${2:?-g needs a title pattern}"; shift 2 ;;
    *) echo "usage: verify.sh [--build] [--record] [-g <title grep>]" >&2; exit 2 ;;
  esac
done
spec=pairingFlowV2iOS
FXA="${FXA_STACK_DIR:-/home/agent/fxa}" MEDIA=/workspace/.fxa-auto-media
mkdir -p "$MEDIA"
rows=()
row() { rows+=("$(printf '%-6s %s' "$1" "$2")"); }

# Preconditions, each a row: a missing one is the reason, not a spec failure.
# _wait <command...>   The Mac and the stack still start for a minute or two after the runner boots.
_wait() { local i; for i in $(seq "${IOS_VERIFY_TRIES:-36}"); do "$@" && return 0; sleep 5; done; return 1; }
_mac_settled() { [ -f /run/fxa-ios/ready ] || [ -f /run/fxa-ios/failed ]; }
_wait _mac_settled
[ -f /run/fxa-ios/ready ] || { echo "FAIL: the Mac is not ready: $(cat /run/fxa-ios/failed 2>/dev/null || echo "see the ios boot log on the manager")"; exit 1; }
source /etc/fxa-ios.env
ios up && row PASS "tunnel to the Mac" || { echo "FAIL: no tunnel to the Mac (ios status)"; exit 1; }
_content_up() { [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost:3030/)" = 200 ]; }
_mac_sees_stack() { [ "$(ios run curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3030/ 2>/dev/null)" = 200 ]; }
_wait curl -sf --max-time 10 -o /dev/null http://localhost:9000/__heartbeat__ && row PASS "auth server up" || { echo "FAIL: the auth server is down: run /fxa-stack"; exit 1; }
_wait _content_up && row PASS "content server up" || { echo "FAIL: the content server is down: run /fxa-stack"; exit 1; }
IOS_VERIFY_TRIES=3 _wait _mac_sees_stack \
  && row PASS "the Mac reaches the stack on localhost:3030" || { echo "FAIL: the Mac cannot reach localhost:3030 through the tunnel (ios status)"; exit 1; }
if [ -n "$build" ] || ! ios xctestrun > /dev/null 2>&1; then
  ios build > /tmp/ios-verify-build.log 2>&1 && row PASS "Firefox iOS built for testing" \
    || { tail -25 /tmp/ios-verify-build.log; echo "FAIL: the Firefox iOS build failed"; exit 1; }
fi
xctestrun="$(ios xctestrun)" || { echo "FAIL: no .xctestrun after the build"; exit 1; }

# Approve the deep link ahead of time. Otherwise iOS asks "Open in Fennec?", and the XCUITest taps that prompt once at most.
xcrun simctl spawn "$IOS_UDID" defaults write com.apple.launchservices.schemeapproval \
  'com.apple.CoreSimulator.CoreSimulatorBridge-->fennec' -string org.mozilla.ios.Fennec < /dev/null \
  || row WARN "the simulator may ask to open the link in Firefox"

# _pw_passed <exit> <log>   Playwright passed: it exited 0, and its summary has a passed count and no failed or flaky one.
_pw_passed() { [ "$1" = 0 ] && grep -qE '^ *[0-9]+ passed' "$2" && ! grep -qE '^ *[0-9]+ (failed|flaky)' "$2"; }

run() {
  local rc=0 out="$MEDIA/ios-${spec}-try$1.mp4"
  local -a g=()
  [ -n "$grep_t" ] && g=(-g "$grep_t")
  [ -n "$record" ] && ios record start > /dev/null
  # xcrun, xcodebuild and PlistBuddy are the ios shims: the spec's IOSSupplicant drives the Mac through them.
  ( cd "$FXA/packages/functional-tests" && env IOS_PAIRING_V2_ENABLED=1 FIREFOX_IOS_PROJECT_DIR="$IOS_LOCAL_ROOT" \
      IOS_XCTESTRUN="$xctestrun" IOS_SIMULATOR_UDID="$IOS_UDID" \
      timeout 900 xvfb-run -a npx playwright test "$spec" --project=local --reporter=list ${g[@]+"${g[@]}"} ) > "/tmp/ios-verify-$1.log" 2>&1 || rc=$?
  [ -n "$record" ] && { ios record stop "$out" && row INFO "video: $out" || row WARN "recording: no simulator video"; }
  cp "/tmp/ios-verify-$1.log" "$MEDIA/ios-${spec}-try$1-spec.log"
  _pw_passed "$rc" "/tmp/ios-verify-$1.log"
}
verdict=FAIL
if run 1; then verdict=PASS; row PASS "$spec"
else
  row FAIL "$spec, try 1: $(grep -m1 -iE 'error:|skipped|timeout' /tmp/ios-verify-1.log | cut -c1-120)"
  if run 2; then verdict=PASS; row PASS "$spec, try 2 (try 1 failed)"
  else row FAIL "$spec, try 2: $(grep -m1 -iE 'error:|skipped|timeout' /tmp/ios-verify-2.log | cut -c1-120)"; fi
fi

ios shot "$MEDIA/ios-${spec}.png" && row INFO "screen: $MEDIA/ios-${spec}.png"

printf '\n%s\n' "${rows[@]}"
echo "ios-verify: ${verdict}"
[ "$verdict" = PASS ]
