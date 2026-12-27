#!/bin/bash
# GCE only: Tart mounts the host slot instead. The lock hash lets a later
# install be skipped when the lock did not move.
set -euo pipefail

echo "==> Cloning mozilla/fxa into /home/agent/fxa"
sudo -u agent git clone --quiet https://github.com/mozilla/fxa.git /home/agent/fxa
cd /home/agent/fxa
# The image already holds main's .nvmrc Node; FxA's preinstall refuses any other.
[ "$(node -v | tr -d v)" = "$(tr -d 'v \n' < .nvmrc)" ] || { echo "==> ERROR: node $(node -v) is not .nvmrc $(cat .nvmrc); main moved during the build, run it again"; exit 1; }
echo "==> Node: $(node --version) (.nvmrc $(cat .nvmrc))"
sudo -u agent bash -c 'source /etc/agent-env.sh && yarn install --immutable' || {
  echo '==> yarn install failed; build logs:'; cat /tmp/xfs-*/build.log 2>/dev/null | tail -60; exit 1
}
# `npx glean` pip-installs glean_parser into a venv, and the VM's DNS refuses PyPI. Bake the venv; VIRTUAL_ENV points the CLI at it,
# and OFFLINE stops its pip upgrade. Nothing else in FxA reads OFFLINE.
gv="$(sed -n 's/^const GLEAN_PARSER_VERSION = "\(.*\)";$/\1/p' node_modules/@mozilla/glean/dist/cli/cli.js)"
[ -n "$gv" ] || { echo '==> ERROR: no GLEAN_PARSER_VERSION in @mozilla/glean'; exit 1; }
python3 -m venv /opt/glean-venv && /opt/glean-venv/bin/pip install -q wheel "glean_parser~=${gv}"
echo 'export VIRTUAL_ENV=/opt/glean-venv OFFLINE=1' >> /etc/agent-env.sh
echo "==> glean_parser $(/opt/glean-venv/bin/python -c 'import glean_parser; print(glean_parser.__version__)') baked (~=${gv})"
# fxa-start runs pm2 against this tree and needs the build that the repo's `pm2-all.sh start` runs first: without it auth dies on a missing FTL basePath and content on a missing dist/libs/shared/l10n.
# The build needs the translations repo in external/l10n (l10n-prime). Every output is gitignored, so none can reach a PR.
# nx can exit non-zero on a flaky l10n-prime retry that still made the outputs, so assert the outputs, not the exit code.
sudo -u agent bash -c 'source /etc/agent-env.sh && yarn l10n:clone' >/dev/null
# NODE_ENV as CI's build job: agent-env's development fails payments-next's prerender (useContext of null).
sudo -u agent bash -c 'source /etc/agent-env.sh && NODE_ENV=test npx nx run-many -t build --all --exclude=fxa-dev-launcher' > /tmp/nx-build.log 2>&1 \
  || echo "==> nx build exited non-zero; checking outputs (log: /tmp/nx-build.log)"
for f in dist/libs/shared/l10n libs/accounts/email-renderer/public/locales/en \
         packages/fxa-auth-server/public/locales/en/auth.ftl; do
  [ -e "$f" ] || { echo "==> ERROR: build output missing: $f"; tail -40 /tmp/nx-build.log; exit 1; }
done
# The auth-server tests need signing and VAPID keys, which git ignores.
sudo -u agent bash -c 'source /etc/agent-env.sh && NODE_ENV=dev yarn workspace fxa-auth-server gen-keys' >/dev/null
# Playwright browsers for the pinned version, in the agent's cache: agent-init's boot-time install never runs on GCE (/workspace is linked after that unit), and this saves a large download on each boot.
sudo -u agent bash -c 'source /etc/agent-env.sh && cd /home/agent/fxa/packages/functional-tests && npx playwright install chromium firefox' \
  || { echo '==> ERROR: playwright install failed'; exit 1; }
echo "==> Playwright browsers baked ($(du -sh /home/agent/.cache/ms-playwright | cut -f1))"
# Start the stack once. Settings keeps its webpack cache (a first page in 8 s, not 35 s), and the database keeps its patches.
# An image without them still works, so a failure only warns.
[ -e /workspace ] || { ln -s /home/agent/fxa /workspace; own_link=1; }
systemctl start mysql redis-server firestore-emulator goaws || true
cache=/home/agent/fxa/packages/fxa-settings/node_modules/.cache/default-development/index.pack
sudo -u agent -H bash -c 'cd && source /etc/agent-env.sh && timeout 600 fxa-start' > /tmp/fxa-start-bake.log 2>&1 || echo "==> WARN: the stack did not start in the build; see /tmp/fxa-start-bake.log"
# webpack writes the cache once it is idle.
for i in $(seq 60); do [ -s "$cache" ] && break; sleep 2; done; sleep 10
[ -s "$cache" ] && echo "==> Settings build cache baked ($(du -sh "$(dirname "$cache")" | cut -f1))" || echo "==> WARN: no settings build cache; the first stack start is slow"
sudo -u agent -H bash -c 'cd && source /etc/agent-env.sh && fxa-start --stop && rm -rf ~/.pm2/logs/*' > /dev/null 2>&1 || true
rm -rf /tmp/fxa-start.stamp /tmp/*-pm2.config.js /tmp/fxa-proxy.conf /tmp/nginx*; [ -z "${own_link:-}" ] || rm -f /workspace
# Outside the tree: anything inside would be pulled back and staged into the PR.
sha256sum yarn.lock | cut -d" " -f1 > /home/agent/.image-lock-hash
echo "==> Clone baked ($(du -sh /home/agent/fxa | cut -f1))"
# The FxA team's docs repo: a session that picks it finds the clone and only fetches its commit.
sudo -u agent git clone --quiet https://github.com/mozilla/ecosystem-platform.git /home/agent/ecosystem-platform
echo "==> ecosystem-platform baked ($(du -sh /home/agent/ecosystem-platform | cut -f1))"
