---
name: ios-verify
description: Use to prove an FxA or Firefox iOS change on iOS - runs the iOS pairing spec across the FxA stack on this runner, desktop Nightly and Firefox iOS in the simulator on the run's Mac, saves a screenshot, and prints a PASS or FAIL verdict. With --record, a video of the simulator.
---

# iOS verify

The FxA stack and desktop Nightly run on this Linux runner. Firefox iOS runs in a simulator on a
macOS instance that belongs to this run. You drive the Mac with the `ios` helper; `xcrun`,
`xcodebuild` and `PlistBuddy` on this runner are shims that run on the Mac over ssh, so the FxA
iOS spec works unchanged. The Mac reaches the stack on `localhost` through a reverse tunnel.

One command proves that FxA, desktop Firefox and Firefox iOS still work together:

    bash ~/.claude/skills/ios-verify/verify.sh            # the v2 iOS pairing spec
    bash ~/.claude/skills/ios-verify/verify.sh --build    # sync and rebuild Firefox iOS first
    bash ~/.claude/skills/ios-verify/verify.sh -g "<title>"   # one test by title

It checks that the Mac is ready, the tunnel is up, the stack answers, and the simulator can load
`http://localhost:3030`. It builds Firefox iOS when no test build exists. It runs
`pairingFlowV2iOS` with `IOS_PAIRING_V2_ENABLED=1` on `--project=local`. It passes only when
Playwright exits 0 with a passed count and no failed or flaky one: a skipped spec is a FAIL. On a
fail it runs the spec once more and says so.

A `KNOWN` row is the one failure that keeps the verdict PASS: the deep-link test passed, and the page's
hand-off link differs from the QR's link only in the missing `utm_content`, which is an FxA issue. Put
that row in your report, and do not call the hand-off test passed.

Evidence goes to `/workspace/.fxa-auto-media/`: `ios-<spec>.png` is the simulator at the end.
Print the verdict table it ends with.

## The Mac

    ios status                 # tunnel, simulator and Xcode on the Mac
    ios sync                   # copy ~/firefox-ios to the Mac (build output stays there)
    ios build                  # sync, then build-for-testing the SyncIntegrationTestPlan
    ios run '<command>'        # run a command on the Mac in the Firefox iOS checkout
    ios shot <png>             # screenshot the simulator to this runner

Edit Firefox iOS in `~/firefox-ios` here, not on the Mac: `ios sync` overwrites the Mac's copy.
A cold build takes about 3 minutes. The simulator is off during it. The Mac is deleted when the run ends, so keep nothing there.

## Record the flow

    bash ~/.claude/skills/ios-verify/verify.sh --record

`--record` saves `ios-<spec>-try<N>.mp4` per try: the simulator screen (`simctl io recordVideo`).
Review it before you share it. Take a frame every 4 s
(`node ~/.claude/skills/fxa-page-shot/page-shot.mjs frames <video> --every 4`), read every
contact sheet, and check that it ends on the signed-in state on the phone.

Your own reproduction checks still come first: a spec proves the flow works, not that your bug
is gone. Add a check for the bug itself, with its output.
