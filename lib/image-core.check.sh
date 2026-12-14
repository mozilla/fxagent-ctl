#!/usr/bin/env bash
# Offline check of the core runner image (packer/core.pkr.hcl): it runs no FxA script, each split script
# skips its FxA part with AGENT_IMAGE_KIND=core and keeps it by default, the FxA template is unchanged,
# and only a team in FXA_CORE_IMAGE_TEAMS with no FxA stack builds on and boots from the core base.
#   bash lib/image-core.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/.." && pwd)"; P="$root/packer" S="$root/packer/scripts"
t="$(mktemp -d "${TMPDIR:-/tmp}/imagecore.XXXXXX")"; trap 'rm -rf "$t"' EXIT
scripts() { grep -o 'scripts/[0-9a-z-]*\.sh' "$1" | cut -d/ -f2 | sed 's/\.sh$//' | tr '\n' ' '; }

# The templates.
check "the core template runs only the core scripts, in the FxA template's order" \
  "01-base 02-node 03b-toolchain 04-claude 05-proxy 06-agent-init 08-playwright 10-agent-guide 07-cleanup 12-gce-startup 14-tools-check " "$(scripts "$P/core.pkr.hcl")"
check "the core template runs no FxA script" "" "$(scripts "$P/core.pkr.hcl" | tr ' ' '\n' | grep -E '^(03-infra|09-|11-|13-|15-|16-)')"
check "the FxA template's scripts are what they were" \
  "01-base 02-node 03-infra 03b-toolchain 04-claude 05-proxy 06-agent-init 08-playwright 09-fxa-services 10-agent-guide 07-cleanup 11-gce-clone 15-firefox 16-fxa-strapi 13-android 12-gce-startup 14-tools-check " "$(scripts "$P/fxa-dev.pkr.hcl")"
check "the FxA template sets no image kind: its scripts take the default" 0 "$(grep -c AGENT_IMAGE_KIND "$P/fxa-dev.pkr.hcl")"
n="$(grep -c 'scripts/' "$P/core.pkr.hcl")"
check "each core script gets AGENT_IMAGE_KIND=core, and its command passes it on" "$n|$n" \
  "$(grep -c 'environment_vars  = \["AGENT_IMAGE_KIND=core"\]' "$P/core.pkr.hcl")|$(grep -c "execute_command   = \"sudo bash -c '{{ .Vars }} {{ .Path }}'\"" "$P/core.pkr.hcl")"
inline() { sed -n '/^    inline = \[$/,/^    \]$/p' "$1"; }
check "the core image makes the agent user as the FxA image does" "$(inline "$P/fxa-dev.pkr.hcl" | cksum)" "$(inline "$P/core.pkr.hcl" | cksum)"
check "the core image's family is agent-core" 1 "$(grep -A2 '^variable "vm_name"' "$P/core.pkr.hcl" | grep -c 'default = "agent-core"')"
check "a team image keeps today's base and family by default" "1|1" \
  "$(grep -A2 '^variable "base"' "$P/team.pkr.hcl" | grep -c 'default = "fxa-dev-base"')|$(grep -A2 '^variable "family"' "$P/team.pkr.hcl" | grep -c 'default = ""')"

# Each split script names the guard; 03b stops before its first FxA step.
for s in 03b-toolchain 06-agent-init 10-agent-guide 14-tools-check; do
  check "$s.sh has a core guard" 1 "$(grep -c 'AGENT_IMAGE_KIND:-fxa' "$S/$s.sh" | sed 's/^[1-9][0-9]*$/1/')"
done
check "03b-toolchain.sh stops a core build before Nightly, the storage tools and the Sync server" \
  '[ "${AGENT_IMAGE_KIND:-fxa}" != core ] || exit 0' "$(grep -B1 -x nightly "$S/03b-toolchain.sh" | head -1)"
check "10-agent-guide.sh installs the guide before its core exit" "1" \
  "$(awk '/install -m 0644 .*vm-agent-guide.md/ { g = NR } /AGENT_IMAGE_KIND:-fxa/ { k = NR } /vm-agent-context.md <</ { c = NR } END { print (g < k && k < c) }' "$S/10-agent-guide.sh")"

# 06-agent-init.sh, run with its paths under $t and its commands stubbed.
mkdir -p "$t/stub"
for c in systemctl iptables mysqladmin runuser rsync chown su; do printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$t" > "$t/stub/$c"; done
printf '#!/bin/sh\nexit 1\n' > "$t/stub/mount"
printf '#!/bin/sh\necho "default via 10.0.0.1 dev eth0"\n' > "$t/stub/ip"
printf '#!/bin/sh\necho 10.0.0.5\n' > "$t/stub/hostname"
printf '#!/bin/sh\necho PONG\n' > "$t/stub/redis-cli"
chmod +x "$t"/stub/*
# build <kind>   Run the script for that image kind into $t/<kind>; an empty kind is the default.
build() {
  local d="$t/${1:-default}"; mkdir -p "$d/etc/systemd/system" "$d/bin"
  sed -e "s#/etc/#$d/etc/#g" -e "s#/usr/local/bin/#$d/bin/#g" -e "s#/mnt/shared#$d/mnt#g" -e "s#/run/systemd#$d/run#g" -e "s#/workspace#$d/ws#g" "$S/06-agent-init.sh" > "$d/06.sh"
  ( [ -z "$1" ] || export AGENT_IMAGE_KIND="$1"; PATH="$t/stub:$PATH" bash "$d/06.sh" > "$d/out" 2>&1 ); echo $?
}
boot() { : > "$t/calls"; PATH="$t/stub:$PATH" bash "$t/$1/bin/agent-init.sh" > "$t/$1/boot.out" 2>&1; echo "$?|$(grep -c '^systemctl start' "$t/calls")"; }
fxa_env='MYSQL|REDIS|FIRESTORE|FIREFOX|SNS_TOPIC|AWS_|GEODB|FXA_L10N|PROXY_SETTINGS|NODE_ENV'
check "the default build and an fxa build both install" "0|0" "$(build "")|$(build fxa)"
check "the default build is an FxA build: the same env file, no marker" "0|" \
  "$(cmp -s "$t/default/etc/agent-env.sh" "$t/fxa/etc/agent-env.sh"; echo $?)|$(cat "$t/default/etc/agent-image-kind" 2>/dev/null)"
check "an FxA image keeps the FxA env" "1|1" \
  "$(grep -c '^export AUTH_MYSQL_HOST=localhost$' "$t/fxa/etc/agent-env.sh")|$(grep -c '^export FIREFOX_BINARY=' "$t/fxa/etc/agent-env.sh")"
check "a core build installs, and writes the marker" "0|core" "$(build core)|$(cat "$t/core/etc/agent-image-kind" 2>/dev/null)"
check "a core image has the agent's own env and no FxA env" "1|1|0" \
  "$(grep -c '^export DISABLE_AUTOUPDATER=1$' "$t/core/etc/agent-env.sh")|$(grep -c '^export NODE_OPTIONS=' "$t/core/etc/agent-env.sh")|$(grep -cE "$fxa_env" "$t/core/etc/agent-env.sh")"
check "the core env is the start of the FxA env" 0 \
  "$(head -c "$(wc -c < "$t/core/etc/agent-env.sh" | tr -d ' ')" "$t/fxa/etc/agent-env.sh" | cmp -s - "$t/core/etc/agent-env.sh"; echo $?)"
check "the boot script is the same in both images" 0 \
  "$(sed "s#$t/core/#$t/fxa/#g" "$t/core/bin/agent-init.sh" | cmp -s - "$t/fxa/bin/agent-init.sh"; echo $?)"
# MySQL, Redis, the Firestore emulator (goaws only when its binary is there).
check "an image with no marker starts the FxA services at boot" "0|3" "$(boot fxa)"
check "a core image starts none at boot, and still sets the firewall" "0|0|1" "$(boot core)|$(grep -c '^iptables -A OUTPUT -d 10.0.0.0/8 -j DROP' "$t/calls")"
check "a core image's boot adds no FxA bind address to the env" 0 "$(grep -c 'HOST=0.0.0.0' "$t/core/etc/agent-env.sh")"

# 14-tools-check.sh: a core image has no Nightly and no Sync server, and must still pass.
mkdir -p "$t/tb" "$t/opt" "$t/pw"
for b in node claude codex; do printf '#!/bin/sh\necho "%s 1.0"\n' "$b" > "$t/tb/$b"; done
printf '#!/bin/sh\n[ "$1" = -u ] && shift 2; exec "$@"\n' > "$t/tb/sudo"; chmod +x "$t"/tb/*
tools() { ( [ -z "$1" ] || export AGENT_IMAGE_KIND="$1"; PATH="$t/tb:$PATH" OPT="$t/opt" PW="$t/pw" bash "$S/14-tools-check.sh" > "$t/tools.out" 2>&1 ); echo "$?|$(grep -c '^ok ' "$t/tools.out")"; }
check "the tool check passes a core image with only Node and the agent CLIs" "0|3" "$(tools core)"
check "the tool check still fails an FxA image with no Nightly or Sync server" "1|2" "$(tools "" | cut -d'|' -f1)|$(grep -cE '^FAIL (firefox nightly|syncserver)' "$t/tools.out")"

# The build command: which template and which variables.
( pat='/^vm_image_build() {/,/^}/p'; eval "$(sed -n "$pat" "$here/vm-gce.sh")"
  SANDBOX_ROOT="$t/root" FXA_GCE_PROJECT=p FXA_GCE_ZONES=z-a LOG_DIR="$t"; mkdir -p "$SANDBOX_ROOT/packer" "$SANDBOX_ROOT/profiles/merino"; : > "$SANDBOX_ROOT/profiles/merino/image.sh"
  vm_guide_build() { :; }; _gce_zone_order() { echo z-a; }; _gce_disk_type() { echo hyperdisk-balanced; }
  packer() { case "$1" in init) return 0 ;; esac; echo "$*" > "$t/pk"; return 0; }
  args() { : > "$t/pk"; vm_image_build "$@" >/dev/null 2>&1; cat "$t/pk"; }
  a="$(unset FXA_CORE_IMAGE_TEAMS; args)"
  check "image build: the FxA template, as before" "1|0" "$(grep -c -- '-var vm_name=fxa-dev-base fxa-dev.pkr.hcl$' <<< "$a")|$(grep -c 'core' <<< "$a")"
  a="$(FXA_CORE_IMAGE_TEAMS=merino args)"
  check "image build: the list does not change the FxA build" "1|0" "$(grep -c -- '-var vm_name=fxa-dev-base fxa-dev.pkr.hcl$' <<< "$a")|$(grep -c 'core' <<< "$a")"
  a="$(args --core)"
  check "image build --core: the core template, and no FxA image name" "1|0" "$(grep -c ' core.pkr.hcl$' <<< "$a")|$(grep -c 'vm_name=' <<< "$a")"
  a="$(unset FXA_CORE_IMAGE_TEAMS; args --team merino)"
  check "image build --team: today's base and family with no list" "1|0" "$(grep -c -- '-var team=merino -var disk_size_gb=50 team.pkr.hcl$' <<< "$a")|$(grep -c 'base=\|family=' <<< "$a")"
  a="$(FXA_CORE_IMAGE_TEAMS=other,merino-x args --team merino)"
  check "image build --team: a list without the team changes nothing" 0 "$(grep -c 'base=\|family=' <<< "$a")"
  a="$(FXA_CORE_IMAGE_TEAMS=other,merino args --team merino)"
  check "image build --team: a listed team builds on agent-core, in its own family" 1 "$(grep -c -- '-var base=agent-core -var family=fxa-dev-merino-core team.pkr.hcl$' <<< "$a")"
  exit "$fail" ) || fail=1

# The runner's image: only a listed team with no FxA stack boots the core-based one.
load() { ( cd "$root" && HOME="$t/h" FXA_TEAMS_DIR="$t/h" FXA_NO_DOTENV=1 FXA_CORE_IMAGE_TEAMS="$1" bash -c 'source lib/config.sh >/dev/null 2>&1; source lib/pipeline.sh
  pipeline_load "$1" >/dev/null 2>&1 || exit 1; printf "%s|%s" "${FXA_GCE_IMAGE:-}" "${FXA_TEAM_IMAGE:-}"' _ "$2" ); }
mkdir -p "$t/h"; cp "$root/lib/testdata/fxa-team.json" "$t/h/fxa.json"
printf '{ "schema": 1, "name": "merino", "repos": [ { "slug": "mozilla-services/merino-py", "role": "work" } ], "stack": { "kind": "none" }, "prompts": { "goal_md": "g" } }' > "$t/h/merino.json"
check "a team with its own image keeps it with no list" "fxa-dev-merino|1" "$(load "" merino)"
check "a list without the team changes nothing" "fxa-dev-merino|1" "$(load "merino-x,other" merino)"
check "a listed team with no FxA stack boots its core-based image" "fxa-dev-merino-core|1" "$(load "other,merino" merino)"
check "the list does not change FxA's image" "fxa-dev-base|" "$(load "merino,fxa" fxa)"
printf '{ "schema": 1, "name": "merino", "repos": [ { "slug": "mozilla/fxa", "role": "work" } ], "stack": { "kind": "fxa" } }' > "$t/h/merino.json"
check "a listed team with an FxA stack keeps the FxA-based image" "fxa-dev-merino|1" "$(load merino merino)"
check "Firecracker still refuses a team with its own image" 1 "$(grep -c '\[ "${FXA_TEAM_IMAGE:-}" = 1 \] && return 1' "$here/vm-firecracker.sh")"

# The guest scripts that must work on either base.
check "Merino's image.sh deletes the FxA trees only on an FxA base" 1 \
  "$(grep -A1 'if \[ "$(cat /etc/agent-image-kind 2>/dev/null)" != core \]; then' "$root/profiles/merino/image.sh" | grep -c 'rm -rf /home/agent/fxa ')"
check "the desktop mounts the FxA tree only when it is there" 1 \
  "$(grep -A1 'mountpoint -q /srv/workspace && \[ -d /home/agent/fxa \]; then' "$root/templates/desktop-setup.sh" | grep -c 'mount --bind /home/agent/fxa /srv/workspace')"
check "the desktop starts the FxA stack only when the FxA tree is there" 1 "$(grep -c '^if \[ -d /home/agent/fxa \] && ! ss -ltn .*fxa-start' "$root/templates/desktop-setup.sh")"
check "the desktop opens plain Firefox when the FxA dev profile is not there" 1 \
  "$(grep -c '\[ -s ~/fxa-prefs.js \] || ff="/usr/bin/firefox $2"' "$root/templates/desktop-setup.sh")"
check "the desktop user runs no code from the repo, which the agent can write" 0 "$(sed -n "/^sudo -u viewer -H bash/,/^VIEWER\$/p" "$root/templates/desktop-setup.sh" | grep -cE 'import\(|node |/srv/workspace/(node_modules|packages)')"
check "the desktop stops when another user owns its ports" 1 "$(grep -c '^  if \[ "$owners" != viewer \]; then' "$root/templates/desktop-setup.sh")"
for f in packer/scripts/03b-toolchain.sh packer/scripts/06-agent-init.sh packer/scripts/10-agent-guide.sh packer/scripts/14-tools-check.sh \
         profiles/merino/image.sh templates/desktop-setup.sh lib/vm-gce.sh lib/pipeline.sh skills/fxa-manager/vm.sh "$t/core/bin/agent-init.sh"; do
  [ "${f#/}" != "$f" ] || f="$root/$f"
  check "bash -n ${f##*/}" 0 "$(bash -n "$f" 2>/dev/null; echo $?)"
done

# Packer itself, where it is installed: the format needs no plugin, validate needs the googlecompute one.
if command -v packer > /dev/null 2>&1; then
  export CHECKPOINT_DISABLE=1
  check "packer fmt: core.pkr.hcl and team.pkr.hcl" 0 "$(cd "$P" && packer fmt -check core.pkr.hcl > /dev/null 2>&1 && packer fmt -check team.pkr.hcl > /dev/null 2>&1; echo $?)"
  if packer plugins installed 2>/dev/null | grep -q googlecompute; then
    made=""; [ -e "$P/.vm-agent-guide.md" ] || { : > "$P/.vm-agent-guide.md"; made=1; }
    v="-var project=p -var zone=z -var machine_type=m -var disk_type=d"
    check "packer validate: core.pkr.hcl" 0 "$(cd "$P" && packer validate $v core.pkr.hcl > /dev/null 2>&1; echo $?)"
    check "packer validate: team.pkr.hcl on the core base" 0 "$(cd "$P" && packer validate $v -var team=merino -var base=agent-core -var family=fxa-dev-merino-core team.pkr.hcl > /dev/null 2>&1; echo $?)"
    [ -z "$made" ] || rm -f "$P/.vm-agent-guide.md"
  else echo "skip: packer validate (no googlecompute plugin: packer init packer/core.pkr.hcl)"; fi
else echo "skip: packer fmt and validate (packer is not installed)"; fi
exit "$fail"
