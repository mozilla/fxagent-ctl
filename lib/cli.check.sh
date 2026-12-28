#!/usr/bin/env bash
# The fxagent CLI (cli/src/main.js, api.js, auth.js, config.js, proxy.js, ssh.js, sync.js, firefox.js, cli.test.js): its own tests, then ssh and a
# git push through the CLI and the real gateway (desktop-gateway/main.py) to a real sshd, with a fake Google and no IAP.
#   bash lib/cli.check.sh
set -u
unset XDG_CONFIG_HOME   # a GitHub runner sets it, and the CLI reads it before HOME
node -e 'process.exit(+process.versions.node.split(".")[0] >= 22 ? 0 : 1)' 2>/dev/null || { echo "skip: needs Node 22 or later"; exit 0; }
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; pids=""; trap 'kill $pids 2>/dev/null; rm -rf "$tmp"' EXIT
out="$(cd "$root/cli" && node --test test/*.test.js 2>&1)" && echo "ok   the CLI's own tests" || { fail=1; echo "FAIL the CLI's own tests"; grep -A4 "^not ok\|^✖" <<< "$out" | head -40; }

main_tree="$(dirname "$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)")"
py=""; for p in "$root/desktop-gateway/.venv/bin/python3" "$main_tree/desktop-gateway/.venv/bin/python3" python3; do
  "$p" -c 'import aiohttp, google.auth' 2>/dev/null && { py="$p"; break; }
done
sshd="$(command -v sshd || ls /usr/sbin/sshd 2>/dev/null)"
[ -n "$py" ] && [ -n "$sshd" ] || { echo "skip: the ssh path needs sshd and the gateway's packages"; exit "$fail"; }

ssh-keygen -q -t ed25519 -N "" -f "$tmp/host"; ssh-keygen -q -t ed25519 -N "" -f "$tmp/key"; ssh-keygen -q -t ed25519 -N "" -f "$tmp/other"
cp "$tmp/key.pub" "$tmp/authorized"
cat > "$tmp/gw.py" <<'PY'
import base64, json, os, socket, subprocess, sys, time
os.environ.update(IAP_AUDIENCE="t", DESKTOP_BUCKET="t")
import google.auth
google.auth.default = lambda scopes=None: (None, None)
root, tmp, sshd = sys.argv[1:4]
sys.path.insert(0, root + "/desktop-gateway"); import main
from aiohttp import web
def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); return s.getsockname()[1]
main.SSH_PORT, gw = port(), port()
subprocess.Popen([sshd, "-D", "-e", "-f", "/dev/null", "-p", str(main.SSH_PORT), "-h", tmp + "/host", "-o", "ListenAddress=127.0.0.1", "-o", "AuthorizedKeysFile=" + tmp + "/authorized",
                  "-o", "StrictModes=no", "-o", "PidFile=" + tmp + "/sshd.pid", "-o", "UsePAM=no", "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no"], stderr=open(tmp + "/sshd.log", "w"))
# What IAP does: read the caller's token. Google's token endpoint is here too.
async def iap(request):
    b = request.headers.get("Authorization", "..").split(".")[1]
    return json.loads(base64.urlsafe_b64decode(b + "=" * (-len(b) % 4)))["email"] if b else None
async def rec(app, key, fresh=False):
    return {"owner_email": "dev@example.com", "ip": "127.0.0.1", "ssh": True, "expires": 4e9} if key == "agent-abcd12" else None
async def token(request):
    c = base64.urlsafe_b64encode(json.dumps({"email": open(tmp + "/who").read(), "exp": time.time() + 3600}).encode()).decode().rstrip("=")
    return web.json_response({"id_token": f"h.{c}.s"})
async def boxes(request):
    return web.json_response({"sandboxes": [{"name": "agent-abcd12", "state": "active"}]} if request.method == "GET" else {"ok": True})
main.iap_email, main.record = iap, rec
app = web.Application(); app.cleanup_ctx.append(main.session); app.router.add_get("/d/{key}/ssh", main.ssh); app.router.add_post("/token", token); app.router.add_get("/api/sandboxes", boxes); app.router.add_post("/api/sandboxes/agent-abcd12/down", boxes)
web.run_app(app, host="127.0.0.1", port=gw, print=lambda *_: open(tmp + "/port", "w").write(str(gw)))
PY
printf dev@example.com > "$tmp/who"
"$py" "$tmp/gw.py" "$root" "$tmp" "$sshd" > "$tmp/gw.log" 2>&1 & pids="$!"
for _ in $(seq 100); do [ -s "$tmp/port" ] && [ -s "$tmp/sshd.pid" ] && break; sleep 0.1; done
[ -s "$tmp/sshd.pid" ] || { echo "FAIL the test sshd did not start"; tail -5 "$tmp/gw.log" "$tmp/sshd.log"; exit 1; }
pids="$pids $(cat "$tmp/sshd.pid")"; base="http://127.0.0.1:$(cat "$tmp/port")"

mkdir -p "$tmp/home/.config/fxagent"
printf '{"server":"%s","client_id":"c1"}' "$base" > "$tmp/home/.config/fxagent/config.json"; printf '{"c1":"r1"}' > "$tmp/home/.config/fxagent/credentials.json"
printf 'import { main } from "file://%s/cli/src/main.js";\nprocess.exitCode = await main(process.argv.slice(2), { google: { token: "%s/token" } });\n' "$root" "$base" > "$tmp/cli.mjs"
cat > "$tmp/ssh" <<S
#!/bin/bash
exec ssh -F /dev/null -i "\${KEY:-$tmp/key}" -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -o ProxyCommand="env HOME=$tmp/home FXAGENT_TOKEN_STORE=file node $tmp/cli.mjs proxy \${BOX:-agent-abcd12}" -l "$(id -un)" "\$@"
S
chmod +x "$tmp/ssh"
check "a command runs over ssh, and its exit code comes back" "hello|7" "$(o="$("$tmp/ssh" box 'echo hello; exit 7' 2>&1)"; echo "$o|$?")"
check "another ssh key is refused" "255" "$(KEY="$tmp/other" "$tmp/ssh" box true >/dev/null 2>&1; echo $?)"
check "a sandbox that is not there says so" "yes" "$(BOX=agent-zzzz99 "$tmp/ssh" box true 2>&1 | grep -q 'sandbox not found' && echo yes)"

# 40 MB that does not compress, out through the CLI and back.
git init -q --bare "$tmp/remote.git"; git init -q "$tmp/repo"; head -c 40000000 /dev/urandom > "$tmp/repo/big"
g() { git -C "$tmp/repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
g add big; g commit -qm big
GIT_SSH="$tmp/ssh" GIT_SSH_VARIANT=ssh g push -q "box:$tmp/remote.git" HEAD:refs/heads/sync 2>"$tmp/push.log"
check "git push carries 40 MB unchanged" "$(g rev-parse HEAD)" "$(git -C "$tmp/remote.git" rev-parse sync 2>/dev/null)"
check "and the same bytes come back" "$(cksum < "$tmp/repo/big")" "$("$tmp/ssh" box "cat '$tmp/repo/big'" | cksum)"

# sync and pull, between a person's checkout and a sandbox's clone that is behind it.
box="$tmp/box"; mine="$tmp/my repo"; keyd="$tmp/home/.config/fxagent/sandboxes/agent-abcd12"; mkdir -p "$keyd"; cp "$tmp/key" "$keyd/id_ed25519"
m() { git -C "$mine" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
git init -q -b main "$mine"; printf '.env\n' > "$mine/.gitignore"; echo one > "$mine/a"; echo gone > "$mine/old"; m add -A; m commit -qm one
git clone -q "$mine" "$box"; echo local-config > "$box/.env"
echo two > "$mine/a"; m commit -qam two; echo three > "$mine/a"; rm "$mine/old"; echo new > "$mine/new file"; echo SECRET > "$mine/.env"; m add a
printf '#!/bin/sh\nexit 1\n' > "$mine/.git/hooks/pre-push"; chmod +x "$mine/.git/hooks/pre-push"
fx() { ( cd "$mine" && env HOME="$tmp/home" FXAGENT_TOKEN_STORE=file FXAGENT_BIN="$tmp/cli.mjs" FXAGENT_SSH_USER="$(id -un)" FXAGENT_WORKSPACE="$box" FXAGENT_SANDBOX=agent-abcd12 node "$tmp/cli.mjs" "$@" 2>&1 ); }
before="$(m status --porcelain; m rev-parse HEAD)"
said="$(fx sync)"
check "sync sends edits, a new file and a delete; ignored files stay on each side" "three|new|no|local-config" "$(cat "$box/a")|$(cat "$box/new file")|$([ -e "$box/old" ] && echo yes || echo no)|$(cat "$box/.env")"
check "sync names the file that git does not track" "yes" "$(grep -q 'new file' <<< "$said" && echo yes || echo "$said")"
check "sync leaves the person's index, branch and tree as they were" "$before" "$(m status --porcelain; m rev-parse HEAD)"
check "the sandbox is at the person's commit, with the edits not committed" "$(m rev-parse HEAD)" "$(git -C "$box" rev-parse HEAD)"
check "a pull with no edits says so" "The sandbox has no edits." "$(fx pull)"
echo agent > "$box/a"; echo made > "$box/made"
check "sync does not replace edits that the person does not have" "yes|agent" "$(fx sync | grep -q 'fxagent pull' && echo yes)|$(cat "$box/a")"
fx pull > "$tmp/pull"
check "pull puts the edits on a branch, and the working tree stays" "agent|made|three" "$(m show fxagent/agent-abcd12:a)|$(m show fxagent/agent-abcd12:made)|$(cat "$mine/a")"
check "the command that pull prints applies them" "agent|made" "$(cd "$mine" && m add -A; eval "$(tail -1 "$tmp/pull")" >/dev/null 2>&1; echo "$(cat a)|$(cat made)")"
echo mine > "$mine/a"
check "after a pull, a sync goes through" "mine" "$(fx sync >/dev/null; cat "$box/a")"
echo unseen > "$box/a"
check "down stops at edits that the person does not have" "yes" "$(fx down | grep -q 'fxagent pull' && echo yes)"
echo again > "$box/a"; fx pull >/dev/null
check "and after a pull it goes on" "agent-abcd12 is stopped and deleted." "$(fx down; mkdir -p "$keyd"; cp "$tmp/key" "$keyd/id_ed25519")"
check "a second pull moves the same branch" "again" "$(m show fxagent/agent-abcd12:a)"
echo lost > "$box/a"
check "sync --force replaces the edits, and the sandbox keeps a copy" "mine|lost" "$(fx sync --force >/dev/null; cat "$box/a")|$(git -C "$box" show refs/fxagent/replaced:a)"
check "run sends the tree first, runs in the repo, and gives the exit code" "sent|5" "$(echo sent > "$mine/a"; o="$(fx run 'cat a; exit 5')"; echo "$o|$?")"

# firefox: the launcher here is a stub that reads the page and leaves. The sandbox's stack is one small server on two ports.
check "firefox needs an FxA checkout" "yes" "$(fx firefox | grep -q 'FxA checkout' && echo yes)"
cat > "$tmp/stack.mjs" <<'JS'
import http from 'node:http'; import net from 'node:net'; import fs from 'node:fs';
const up = () => new Promise((ok) => { const s = http.createServer((q, r) => { r.statusCode = q.url === '/' || q.url === '/__heartbeat__' ? 200 : 404; r.end('stack'); }).listen(0, '127.0.0.1', () => ok(s.address().port)); });
const free = () => new Promise((ok) => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => ok(p)); }); });
const [a, b, x, y] = [await up(), await up(), await free(), await free()];
fs.writeFileSync(process.argv[2], `${x}:${a} ${y}:${b}`);
JS
node "$tmp/stack.mjs" "$tmp/ports" & pids="$pids $!"; disown
for _ in $(seq 50); do [ -s "$tmp/ports" ] && break; sleep 0.1; done
export FXAGENT_PORTS; FXAGENT_PORTS="$(cat "$tmp/ports")"; web="${FXAGENT_PORTS%%:*}"
mkdir -p "$mine/packages/fxa-dev-launcher/bin"
echo 'const r = await fetch(process.env.PAGE); console.log(`firefox ${process.env.FXA_ENV} ${await r.text()}`);' > "$mine/packages/fxa-dev-launcher/bin/fxa-dev-launcher.mjs"
check "firefox forwards the ports and starts the launcher on the local env" "firefox local stack" "$(PAGE="http://localhost:$web/" fx firefox | grep '^firefox ')"
check "and closes the ports after it" "closed" "$(curl -s -m 2 "http://127.0.0.1:$web/" >/dev/null && echo open || echo closed)"
cat > "$mine/packages/fxa-dev-launcher/bin/fxa-dev-launcher.mjs" <<'JS'
import { execFileSync } from 'node:child_process';
execFileSync('pkill', ['-f', `ssh .*-L ${process.env.WEB}:127.0.0.1`]);
let t = ''; for (let i = 0; !t && i < 100; i++) { await new Promise((r) => setTimeout(r, 100)); t = await fetch(process.env.PAGE).then((r) => r.text(), () => ''); }
console.log(`again ${t}`);
JS
check "a cut connection comes back while Firefox runs" "again stack" "$(WEB="$web" PAGE="http://localhost:$web/" fx firefox | grep '^again ')"
stackport="${FXAGENT_PORTS#*:}"; stackport="${stackport%% *}"
check "a port in use is named, and nothing starts" "yes" "$(FXAGENT_PORTS="$stackport" fx firefox | grep -q "in use on this machine: $stackport" && echo yes)"
check "a stack that does not answer is an error" "yes" "$(FXAGENT_PORTS="$web:1 ${FXAGENT_PORTS##* }" fx firefox --wait 2 | grep -q 'does not answer' && echo yes)"

mkdir -p "$tmp/home/.config/fxagent/sandboxes/agent-zzzz99"; cp "$tmp/key" "$tmp/home/.config/fxagent/sandboxes/agent-zzzz99/id_ed25519"
check "a sync to a sandbox that ended says so" "fxagent: could not send the code: sandbox not found: it may have ended" "$(fx sync --sandbox agent-zzzz99)"
printf other@example.com > "$tmp/who"
check "another person is refused before ssh, even with the key" "yes" "$("$tmp/ssh" box true 2>&1 | grep -q 'cannot use this sandbox' && echo yes)"
exit "$fail"
