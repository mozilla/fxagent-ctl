#!/bin/bash
# Provision the manager VM from the laptop. Safe to run again.
#   bash infra/gce/manager.sh [project] [zone]
#   bash infra/gce/manager.sh sync [project] [zone]   pull both repos on the VM
#     after a push from the laptop; restarts only the services already running.
#   bash infra/gce/manager.sh oauth [project] [zone]  (FXA_OAUTH_ONLY=<connector>: only that one) sign the MCP gateway in to
#     Runlayer in your browser; the refresh token goes straight to the VM.
# Sends your Claude setup and the .env files without their secrets, then runs
# manager-setup.sh on the VM as root. The secrets come from Secret Manager on the VM.
set -euo pipefail
MODE=provision; case "${1:-}" in sync|oauth) MODE="$1"; shift ;; esac
P="${1:-moz-fx-dev-vbudhram-sandbox}" Z="${2:-us-central1-b}" VM=fxa-manager
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BOT="${ROOT}/../fxa-agent-bot"
# The shared connection, when it is up: plain ssh over it is faster than a new gcloud ssh.
ssh_vm() {
  local m="$HOME/.ssh/fxa-mux-$VM"
  if ssh -S "$m" -O check x 2>/dev/null; then ssh -S "$m" -o ControlMaster=no x "$1"
  else gcloud compute ssh "$VM" --tunnel-through-iap --zone "$Z" --project "$P" --quiet --command "$1"; fi
}

# fxa_put <path on the VM>   Write stdin there as fxa, mode 600: root must not write below a home that fxa owns, where a link can aim it.
fxa_put() { ssh_vm "cd / && sudo -u fxa sh -c 'umask 077; mkdir -p \"\${1%/*}\" && rm -f \"\$1.new\" && cat > \"\$1.new\" && mv -f \"\$1.new\" \"\$1\"' sh '$1'"; }

if [ "$MODE" = oauth ]; then
  # The refresh token stays in this variable and goes straight to the VM.
  j="$(python3 "$ROOT/infra/mcp-gateway/oauth-login.py")"
  [ -n "$j" ] || { echo "ERROR: no sign-in result; the VM keeps its old token." >&2; exit 1; }
  if [ -n "${FXA_OAUTH_ONLY:-}" ]; then
    # Only some connectors signed in: merge them in, so the others keep their sign-in.
    printf '%s' "$j" | ssh_vm 'cd / && sudo -u fxa bash -o pipefail -c "umask 077; f=/home/fxa/.config/fxa/mcp-gateway-oauth.json; test -s \$f && rm -f \$f.new && jq -s \".[0] * .[1]\" \$f - > \$f.new && mv -f \$f.new \$f" && sudo systemctl restart fxa-mcp-gateway.service'
  else
    printf '%s' "$j" | fxa_put /home/fxa/.config/fxa/mcp-gateway-oauth.json
    ssh_vm 'sudo systemctl restart fxa-mcp-gateway.service'
  fi
  echo "gateway signed in; the VM renews its access token from now on"
  exit 0
fi

if [ "$MODE" = sync ]; then
  # Fast-forward only: a checkout edited on the VM stops the sync instead of
  # being overwritten. The bot and the dashboard load the code at start.
  # One sync at a time: two npm ci runs at once in the bot tree left the live bot without a file.
  # Root installs its scripts from the commit that is main on GitHub, sent from here: never from the VM's checkout, which fxa owns.
  git -C "$ROOT" fetch -q origin main
  sha="$(git -C "$ROOT" rev-parse FETCH_HEAD)"
  sec="$(git -C "$ROOT" show "$sha:infra/gce/fxa-secrets.sh" | base64 | tr -d '\n')"
  rec="$(git -C "$ROOT" show "$sha:infra/gce/teams-reconcile.sh" | base64 | tr -d '\n')"
  { printf 'SEC=%s\nREC=%s\n' "$sec" "$rec"; cat <<'SYNC'
main() {
  # Only root opens the lock: fxa could hold a lock that it can open, and stop every sync.
  touch /run/fxa-sync.lock; chmod 600 /run/fxa-sync.lock; exec 9</run/fxa-sync.lock
  flock -n 9 || { echo "another sync runs; waiting for it (up to 10 min)"; flock -w 600 9; } || { echo "sync: another sync still runs after 10 min; nothing changed"; exit 1; }
  sudo -u fxa -H bash -c '
    set -e
    old="$(git -C ~/Desktop/working2/fxa-sandbox-ctl rev-parse HEAD)"
    for r in fxa-sandbox-ctl fxa-agent-bot; do
      d=~/Desktop/working2/$r
      if [ -n "$(git -C "$d" status --porcelain --untracked-files=no)" ]; then echo "$r: local edits on the VM; not pulled"; continue; fi
      git -C "$d" pull -q --ff-only && echo "$r: $(git -C "$d" log --oneline -1)"
    done
    # The gateway loads gateway.py once at start: a changed file needs the restart below.
    git -C ~/Desktop/working2/fxa-sandbox-ctl diff --quiet "$old" HEAD -- infra/mcp-gateway/gateway.py || touch ~/.fxa-gateway-changed
    (cd ~/Desktop/working2/fxa-agent-bot && npm ci --silent --omit=dev)
    for s in ~/Desktop/working2/fxa-sandbox-ctl/skills/*/; do ln -sfn "${s%/}" ~/.claude/skills/"$(basename "$s")"; done
    # The snapshot refresh runs from copies on the Firecracker host; a stopped host gets them on its next fc refresh.
    (cd ~/Desktop/working2/fxa-sandbox-ctl && ./fxa-sandbox-ctl fc install) || echo "fc install failed; run vm.sh fc install"
    (cd ~/Desktop/working2/fxa-sandbox-ctl && ./fxa-sandbox-ctl answer refresh "$old") || true
    # New code can put new fields in the teams index, and else only a saved record or a profile sync rebuilds it.
    (cd ~/Desktop/working2/fxa-sandbox-ctl && ./fxa-sandbox-ctl profile index) || echo "WARN: the teams index was not rebuilt; run fxa-sandbox-ctl profile index on the manager"
  '
  # A changed fxa-secrets: install it as root only when it is not empty and parses, then
  # run it once, before the restarts below read the .env files it writes.
  if root_install "$SEC" /usr/local/sbin/fxa-secrets; then
    echo "installed fxa-secrets" && /usr/local/sbin/fxa-secrets | tail -1
  fi
  # The team pass reconciler runs as root too (systemctl): the same install-when-changed rule.
  if root_install "$REC" /usr/local/sbin/fxa-teams-reconcile; then
    echo "installed fxa-teams-reconcile" && /usr/local/sbin/fxa-teams-reconcile --install
  fi
  # The LLM proxy reads only llm-proxy.env once fxa-secrets wrote it: a sync moves an older unit there, not only a reprovision.
  u=/etc/systemd/system/fxa-llm-proxy.service e=/home/fxa/.config/fxa/llm-proxy.env
  if sudo test -s $e && sudo grep -qx "EnvironmentFile=-/home/fxa/Desktop/working2/fxa-sandbox-ctl/.env" $u; then
    sudo sed -i "s#^EnvironmentFile=-/home/fxa/Desktop/working2/fxa-sandbox-ctl/.env\$#EnvironmentFile=-$e#" $u && sudo systemctl daemon-reload \
      && echo "the LLM proxy unit now reads llm-proxy.env; when no session is at work: vm.sh sys sudo systemctl restart fxa-llm-proxy"
  fi
  # The MCP gateway restarts only for a changed gateway.py: a restart drops the connector calls in flight.
  if sudo test -e /home/fxa/.fxa-gateway-changed; then
    sudo rm -f /home/fxa/.fxa-gateway-changed; sudo systemctl restart fxa-mcp-gateway && echo "restarted fxa-mcp-gateway"
  fi
  for u in fxa-agent-bot fxa-dashboard; do systemctl is-active -q $u && sudo systemctl restart $u && echo "restarted $u"; done; true
}
# root_install <base64> <path>   Install a changed script; false when it is the same, empty or does not parse.
root_install() {
  local n rc; n="$(mktemp)"; base64 -d <<< "$1" > "$n"
  [ -s "$n" ] && bash -n "$n" && ! cmp -s "$n" "$2" && install -m 700 -o root -g root "$n" "$2"; rc=$?
  rm -f "$n"; return "$rc"
}
cd / && main < /dev/null
SYNC
  } | ssh_vm 'sudo bash -s'
  exit 0
fi

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# Your Claude setup. Skills that link into this repo are linked again on the
# VM, from its own clone; everything else is copied.
(cd ~/.claude && COPYFILE_DISABLE=1 tar --no-xattrs -czf "$tmp/claude.tgz" \
  CLAUDE.md settings.json hooks $(find skills -mindepth 1 -maxdepth 1 -type d ! -type l))

# The .env files without their secrets. The VM drops the laptop-only lines:
# impersonation (it runs as the service account) and the key path.
grep -vE '^(ANTHROPIC_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|FXA_GCE_SERVICE_ACCOUNT|GITHUB_APP_PEM|FXA_GCE_SSH_DIRECT)=' "${ROOT}/.env" | grep -E '^[A-Z_]+=' > "$tmp/ctl.env.base"
{ echo "GITHUB_APP_PEM=/home/fxa/.config/fxa/github-app.pem"
  echo "FXA_GCE_SSH_DIRECT=1"
  # The VM's list price with its disk: the dashboard's always-on cost.
  echo "FXA_MANAGER_HOURLY_USD=0.16"
  # Runners reach Claude through the proxy on this VM, never with the key,
  # and MCP tools through the gateway beside it.
  ip="$(gcloud compute instances describe "$VM" --project "$P" --zone "$Z" --format 'value(networkInterfaces[0].networkIP)')"
  echo "FXA_LLM_PROXY_URL=http://${ip}:8788"
  echo "FXA_MCP_GATEWAY_URL=http://${ip}:8789"; } >> "$tmp/ctl.env.base"
# The laptop's bot .env can be named .env.retired, so no second bot starts there; it still holds these settings.
BOT_ENV="${BOT}/.env"; [ -f "$BOT_ENV" ] || BOT_ENV="${BOT}/.env.retired"
grep -vE '^(SLACK_BOT_TOKEN|SLACK_APP_TOKEN)=' "$BOT_ENV" | grep -E '^[A-Z_]+=' > "$tmp/bot.env.base"
# A secret must never reach these files; stop if one looks like it did.
if grep -qE 'xox[abpr]-|xapp-|ghp_|github_pat_|sk-ant-|PRIVATE KEY' "$tmp/ctl.env.base" "$tmp/bot.env.base"; then
  echo "ERROR: a secret-looking value is in the .env base files; not sending them." >&2; exit 1
fi

# mzcld, the yardstick IAP proxy, is in a private repo the VM cannot fetch: build the
# pinned tag here, with gh's login (go's own fetch has none).
if gh repo clone mozilla/mozcloud "$tmp/mozcloud" -- -q --depth 1 --branch tools/mzcld/v0.3.1 >&2 2>/dev/null \
   && (cd "$tmp/mozcloud/tools/mzcld" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o "$tmp/mzcld" . >&2); then :
else echo "WARN: could not build mzcld; the grafana connector cannot reach yardstick" >&2; fi

# _env_guard <dir> <file>...   Refuse to replace a settings file that differs on the VM: a stale laptop copy must not undo a change made there.
_env_guard() {
  local d="$1" f rc=0; shift
  for f in "$@"; do
    ssh_vm "cd / && sudo -u fxa cat /home/fxa/.config/fxa/$f 2>/dev/null || true" > "$d/$f.vm" 2>/dev/null || true
    [ -s "$d/$f.vm" ] && ! diff -q <(sort "$d/$f.vm") <(sort "$d/$f") >/dev/null || continue
    echo "The VM's $f differs from this laptop's (< VM, > laptop):" >&2
    diff <(sort "$d/$f.vm") <(sort "$d/$f") | grep '^[<>]' >&2 || true
    rc=1
  done
  [ "$rc" = 0 ] || [ "${FXA_ENV_OVERWRITE:-}" = 1 ] || {
    echo "ERROR: not replacing the VM's settings. Copy its change into this laptop's .env (the bot's .env or .env.retired), or rerun with FXA_ENV_OVERWRITE=1." >&2
    return 1; }
}
_env_guard "$tmp" ctl.env.base bot.env.base || exit 1

for f in claude.tgz ctl.env.base bot.env.base mzcld; do
  [ -f "$tmp/$f" ] || continue
  dest=/tmp/fxa-$f; [ "$f" = claude.tgz ] && dest=/tmp/fxa-claude-bundle.tgz
  ssh_vm "umask 077; cat > $dest" < "$tmp/$f"
done
# fxa-secrets and the reconciler live in their own files; setup gets each spliced in at its marker line.
{ grep -E '^(CLAUDE_CODE|CODEX)_VERSION=' "${ROOT}/packer/scripts/03b-toolchain.sh"
  sed -e "/^__FXA_SECRETS__\$/{r ${ROOT}/infra/gce/fxa-secrets.sh" -e 'd;}' -e "/^__FXA_TEAMS_RECONCILE__\$/{r ${ROOT}/infra/gce/teams-reconcile.sh" -e 'd;}' "${ROOT}/infra/gce/manager-setup.sh"; } | ssh_vm 'sudo bash -s'
# The MCP gateway's connectors, when you keep them locally. Credentials stay
# ${VAR} references filled from Secret Manager, so a literal one stops here.
# _literal_cred <file>   True when the file holds a credential, not a ${VAR} reference.
_literal_cred() {
  # A token character after each prefix, so a redact pattern such as CCIPAT_\\w+ is not a credential.
  grep -qE 'Bearer [^$"]|(xox[abpr]-|ghp_|github_pat_|sk-ant-|sntry[a-z]_|glsa_|CCIPAT_)[A-Za-z0-9]|"Circle-Token"[[:space:]]*:[[:space:]]*"[^$]' "$1"
}
G="${HOME}/.config/fxa/mcp-gateway.json"
if [ -f "$G" ]; then
  jq -e . "$G" >/dev/null || { echo "ERROR: $G is not valid JSON." >&2; exit 1; }
  if _literal_cred "$G"; then
    echo "ERROR: $G holds a literal credential; use \${VAR} and Secret Manager." >&2; exit 1
  fi
  fxa_put /home/fxa/.config/fxa/mcp-gateway.json < "$G"
  ssh_vm 'sudo systemctl restart fxa-mcp-gateway.service'
fi
# reporters.tsv maps Jira reporters to GitHub logins for PR assignees. It holds
# emails, so the GCS state mirror leaves it out: send it straight to the VM when
# the VM has none.
R="${HOME}/.claude/state/fxa-ai-fixme/reporters.tsv"
if [ -f "$R" ] && ! ssh_vm 'sudo test -f /home/fxa/.claude/state/fxa-ai-fixme/reporters.tsv'; then
  fxa_put /home/fxa/.claude/state/fxa-ai-fixme/reporters.tsv < "$R"
fi
