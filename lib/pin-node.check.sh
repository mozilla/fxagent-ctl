#!/usr/bin/env bash
# Offline check of the GCE pin's Node step: between the checkout and the install, the runner installs the Node in the
# pinned tree's .nvmrc with 03b-toolchain.sh's node_release, and the pin still answers the pinned sha.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
cd "$tmp"
eval "$(sed -n '/^_gce_pin_runner_tree() {/,/^}/p;/^_gce_pin_build() {/,/^}/p' "$here/agent.sh")"
eval "$(sed -n "/^_PIN_FETCH_SH='/p" "$here/agent.sh")"
# A clone at the image's commit, with .nvmrc 24, and the pinned commit, with .nvmrc 26.
g() { git -c user.name=t -c user.email=t@example.com "$@"; }
r="$tmp/ws"; git init -q "$r"; echo v24.22.1 > "$r/.nvmrc"; g -C "$r" add .nvmrc; g -C "$r" commit -qm one
echo v26.13.1 > "$r/.nvmrc"; g -C "$r" commit -qam two; S="$(git -C "$r" rev-parse HEAD)"; g -C "$r" checkout -q HEAD~1
# The toolchain's node_release, stubbed: it records the version it was asked for.
mkdir -p "$tmp/sb/packer/scripts"
printf 'node_release() {\n  echo "node $1" >> %s/node.log\n}\n' "$tmp" > "$tmp/sb/packer/scripts/03b-toolchain.sh"
SANDBOX_ROOT="$tmp/sb"
# The runner: sudo runs the command as this user, and /workspace is the clone.
sudo() { [ "$1" = -u ] && shift 2; "$@"; }; export -f sudo
vm_exec() { shift; [ "$1" = test ] && return 0; printf '%s\n' "$3" > "$tmp/pin.cmd"; bash -c "${3//\/workspace/$r}"; }
LOG_DIR="$tmp"
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-x FXA_PIN_UNTRUSTED=1 _gce_pin_runner_tree r1 "$tmp" > "$tmp/out" 2>&1; rc=$?
check "the pin checks out the sha and answers it" "0|$S" "$rc|$(git -C "$r" rev-parse HEAD)"
check "node_release gets the pinned tree's .nvmrc, not the image's" "node v26.13.1" "$(cat "$tmp/node.log" 2>/dev/null)"
one="$(git -C "$r" rev-parse HEAD~1)"
# A second try of the pin starts at the pinned commit: the build still compares with the first HEAD.
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-x _gce_pin_runner_tree r1 "$tmp" > /dev/null 2>&1
check "the pin keeps the first HEAD for the build, also when it runs again" "$one" "$(cat "$r/.git/fxa-pin-old" 2>/dev/null)"
vm_exec() { shift 4; bash -c "${3//\/workspace/$r}"; }
check "the build step works in the tree and removes that record" "0|gone" "$(_gce_pin_build r1 /workspace >/dev/null 2>&1; echo $?)|$([ -e "$r/.git/fxa-pin-old" ] && echo there || echo gone)"
vm_exec() { shift; [ "$1" = test ] && return 0; printf '%s\n' "$3" > "$tmp/pin.cmd"; bash -c "${3//\/workspace/$r}"; }
rm -f "$r/.nvmrc" "$tmp/node.log"; g -C "$r" rm -q --cached .nvmrc; g -C "$r" commit -qm three; S="$(git -C "$r" rev-parse HEAD)"
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-y FXA_PIN_UNTRUSTED=1 _gce_pin_runner_tree r1 "$tmp" > /dev/null 2>&1; rc=$?
check "a tree with no .nvmrc pins and installs no Node" "0|none" "$rc|$(cat "$tmp/node.log" 2>/dev/null || echo none)"
# The browsers: installed by the published package when the pin's Playwright is not the image's, before the firewall.
eval "$(sed -n '/^_playwright_v_sh() {/,/^}/p;/^_gce_pin_browsers() {/,/^}/p' "$here/agent.sh")"
mkdir -p "$tmp/bin" "$r/node_modules/playwright-core"
printf '#!/bin/sh\necho "$PWD $*" >> %s/npx.log\n[ -z "${NPX_FAIL:-}" ] || { echo "Error: no route"; exit 1; }\n' "$tmp" > "$tmp/bin/npx"
printf '#!/bin/sh\nshift; exec "$@"\n' > "$tmp/bin/timeout"; chmod +x "$tmp"/bin/*; : > "$tmp/env.sh"
sudo() { shift 3; "$@"; }
vm_exec() { shift; local c="${!#}"; c="${c//\/workspace/$r}"; c="${c//\/etc\/agent-env.sh/$tmp/env.sh}"; PATH="$tmp/bin:$PATH" bash -c "${c//\/tmp\/fxa-pin/$tmp/fxa-pin}"; }
browsers() { rm -f "$tmp/npx.log"; printf '"playwright-core@npm:%s":\n  version: %s\n  resolution: x\n\n"zod@npm:1":\n  version: 9.9.9\n' "$1" "$1" > "$r/yarn.lock"
  printf '{"version":"%s"}' "$2" > "$r/node_modules/playwright-core/package.json"; _gce_pin_browsers r1 /workspace > "$tmp/b.out" 2>&1; echo "$?|$(cat "$tmp/npx.log" 2>/dev/null | sed 's#^/private##')"; }
check "a newer Playwright in the pin installs its browsers, outside the tree" "0|/tmp -y --ignore-scripts playwright-core@1.66.1 install chromium firefox" "$(browsers 1.66.1 1.61.1)"
check "the image's own Playwright installs nothing" "0|" "$(browsers 1.66.1 1.66.1)"
check "a version that is not plain numbers never reaches npx" "0|" "$(browsers '1.2.3;id' 1.61.1)"
npm_lock() { rm -f "$tmp/npx.log" "$r/yarn.lock"; rm -rf "$r/node_modules"; printf '{"packages":{"node_modules/playwright-core":{"version":"%s"}}}' "$1" > "$r/package-lock.json"
  _gce_pin_browsers r1 /workspace > /dev/null 2>&1; echo "$?|$(cat "$tmp/npx.log" 2>/dev/null)"; rm -f "$r/package-lock.json"; mkdir -p "$r/node_modules/playwright-core"; }
check "an npm repo with no install yet gets its browsers too" "0|/tmp -y --ignore-scripts playwright-core@1.61.1 install chromium firefox" "$(npm_lock 1.61.1 | sed 's#|/private#|#')"
check "an npm version that is not plain numbers never reaches npx" "0|" "$(npm_lock '1.2.3;id')"
check "a failed install returns 1 and says why" "1|WARN: the Playwright browsers did not install: Error: no route" "$(export NPX_FAIL=1; browsers 1.66.1 1.61.1 | cut -d'|' -f1)|$(tail -1 "$tmp/b.out")"
check "the browsers install after the read tokens go and before the firewall" "tokens browsers firewall build" \
  "$(sed -n '/^agent_run() {/,/^}/p' "$here/agent.sh" | sed -nE 's/^ *_runner_git_tokens_drop "\$name".*/tokens/p;s/^ *_gce_pin_browsers "\$name".*/browsers/p;s/^ *_setup_egress_firewall "\$name".*/firewall/p;s/^ *inst=.*_gce_pin_build "\$name".*/build/p' | paste -sd' ' -)"
# A tree at its base installs beside the agent (templates/pin-install.sh); any other tree installs before the agent starts.
eval "$(sed -n '/^_pin_install_bg() {/,/^}/p;/^_gce_pin_build() {/,/^}/p' "$here/agent.sh")"; SANDBOX_ROOT="$here/.."
printf '#!/bin/sh\nshift; echo "$*" | cut -d" " -f2-4 >> %s/bg.log\n' "$tmp" > "$tmp/bin/setsid"; printf '#!/bin/sh\necho sync >> %s/bg.log\n' "$tmp" > "$tmp/bin/yarn"; chmod +x "$tmp/bin/setsid" "$tmp/bin/yarn"
command -v sha256sum >/dev/null || { printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$tmp/bin/sha256sum"; chmod +x "$tmp/bin/sha256sum"; }
vm_exec() { shift; [ "$2" = -u ] && shift 3 || shift; local c="${!#}"; c="${c//\/workspace/$r}"; c="${c//\/etc\/agent-env.sh/$tmp/env.sh}"; c="${c//\/usr\/local\/sbin/$tmp}"; c="${c//\/tmp\/fxa-pin/$tmp/fxa-pin}"
  c="${c//sudo -u agent /}"; PATH="$tmp/bin:$PATH" bash -c "${c//\/run\/fxa-install/$tmp/inst}"; }
bgb() { : > "$tmp/bg.log"; rm -rf "$tmp/inst"; local o; o="$(_gce_pin_build r1 /workspace "$1" 2>/dev/null)"; echo "$o|$(sed "s#$r#T#" "$tmp/bg.log")|$(ls "$tmp/inst" 2>/dev/null | grep -c running)"; }
printf '"playwright-core@npm:1.66.1":\n  version: 1.66.1\n\n' > "$r/yarn.lock"; g -C "$r" update-ref refs/remotes/origin/main HEAD
check "a tree at its base installs beside the agent, with the Playwright version it needs" "@@background|T _workspace 1.66.1|1" "$(bgb 1)"
check "a run that may not install beside the agent installs first" "|sync|0" "$(bgb '')"
g -C "$r" commit -q --allow-empty -m four
check "a tree off its base, such as a PR head, installs first" "|sync|0" "$(bgb 1)"
check "a fix run, a resume, a run with no prompt and a team with runtime secrets install first" "4" \
  "$(sed -n '/^agent_run() {/,/^}/p' "$here/agent.sh" | grep '|| bg=""$' | grep -oE 'FXA_PIN_UNTRUSTED|PIPE_RUNTIME_SECRETS|n "\$prompt"|fxa-resume' | sort -u | wc -l | tr -d ' ')"
exit "$fail"
