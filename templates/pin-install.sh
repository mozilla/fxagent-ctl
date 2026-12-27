#!/bin/bash
# pin-install.sh <tree> <id> <playwright version or empty> <build script, base64>
# Runs detached as root on a runner, beside the agent: the browsers and the install of a tree at its base (_pin_install_bg in lib/agent.sh).
# The firewall is up, and Chromium's host is not on the agent's list, so a user of its own downloads the browsers.
# It takes nothing from the agent: root read the version before the agent started.
cd / || exit 1
at="$1" id="$2" v="$3" build="$(printf %s "$4" | base64 -d)"
browsers() {
  local h rc
  id fxa-dl >/dev/null 2>&1 || useradd -r -M -s /usr/sbin/nologin fxa-dl || return 1
  h="$(mktemp -d)" && chown fxa-dl "$h" || return 1
  # Unpacked as the agent, so a link that it plants leads nowhere it cannot write.
  (cd "$h" && runuser -u fxa-dl -- env -i HOME="$h" TMPDIR="$h" PATH=/usr/local/bin:/usr/bin:/bin PLAYWRIGHT_BROWSERS_PATH="$h/b" \
    timeout 240 npx -y --ignore-scripts "playwright-core@$v" install chromium firefox > "$h/log" 2>&1 < /dev/null) \
    && tar -C "$h/b" --exclude ./.links -cf - . \
      | runuser -u agent -- bash -c 'd=/home/agent/.cache/ms-playwright; mkdir -p "$d" && tar -C "$d" -xf -'
  rc=$?; [ "$rc" = 0 ] || echo "WARN: the Playwright browsers did not install: $(grep -m1 '^Error' "$h/log")"
  rm -rf "$h"
}
[ -z "$v" ] || browsers &
sudo -u agent -H bash -c "cd '$at' || exit 1; f=\"\$(git rev-parse --git-dir)/fxa-pin-old\"; old=\$(cat \"\$f\" 2>/dev/null); rm -f \"\$f\"
$build" < /dev/null
wait
echo "$(date -u +%T) ${at}: the install ended"
rm -f "/run/fxa-install/${id}.running"
