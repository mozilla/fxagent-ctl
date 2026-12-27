#!/usr/bin/env bash
# The fxagent CLI (cli/src/main.js, api.js, auth.js, config.js, proxy.js, cli.test.js): its own tests, then ssh and a
# git push through the CLI and the real gateway (desktop-gateway/main.py) to a real sshd, with a fake Google and no IAP.
#   bash lib/cli.check.sh
set -u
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
main.iap_email, main.record = iap, rec
app = web.Application(); app.cleanup_ctx.append(main.session); app.router.add_get("/d/{key}/ssh", main.ssh); app.router.add_post("/token", token)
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
printf other@example.com > "$tmp/who"
check "another person is refused before ssh, even with the key" "yes" "$("$tmp/ssh" box true 2>&1 | grep -q 'cannot use this sandbox' && echo yes)"
exit "$fail"
