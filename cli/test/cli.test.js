// The CLI against a fake dashboard and a fake Google. No network and no real sign-in.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { clean, main } from '../src/main.js';
import { serverUrl, tokenStore } from '../src/config.js';

const jwt = (exp = 3600) => `h.${Buffer.from(JSON.stringify({ email: 'lead@example.com', exp: Date.now() / 1000 + exp })).toString('base64url')}.s`;
let srv, base, google, home, calls, forms, answers, token;

before(async () => {
  srv = http.createServer(async (req, res) => {
    let body = '';
    for await (const x of req) body += x;
    const send = (status, obj, headers = {}) => res.writeHead(status, { 'Content-Type': 'application/json', ...headers }).end(typeof obj === 'string' ? obj : JSON.stringify(obj));
    if (req.url === '/token' || req.url === '/revoke') {
      forms.push([req.url, Object.fromEntries(new URLSearchParams(body))]);
      return send(...token(req.url));
    }
    calls.push({ method: req.method, url: req.url, auth: req.headers.authorization, body: body && JSON.parse(body) });
    const key = `${req.method} ${req.url.split('?')[0]}`;
    const a = answers[key];
    const now = Array.isArray(a) && a.length > 1 ? a.shift() : Array.isArray(a) ? a[0] : a;
    if (now === 'drop') return req.socket.destroy();
    return now ? send(now.status || 200, now.body ?? now, now.headers) : send(404, { error: 'not found' });
  });
  await new Promise((ok) => srv.listen(0, '127.0.0.1', ok));
  base = `http://127.0.0.1:${srv.address().port}`;
  google = { auth: 'https://accounts.example.com/auth', token: `${base}/token`, revoke: `${base}/revoke` };
});
after(() => srv.close());
beforeEach(() => {
  home = fs.mkdtempSync(path.join(os.tmpdir(), 'fxagent-test-'));
  [calls, forms] = [[], []];
  token = () => [200, { id_token: jwt(), refresh_token: 'refresh-1' }];
  answers = {
    'GET /api/team-admin': { user: 'lead@example.com', admin: false, teams: ['fxa'] },
  };
});

const dir = () => path.join(home, '.config', 'fxagent');
async function run(argv, { signed = true, stdin, env = {}, ...deps } = {}) {
  if (signed) {
    fs.mkdirSync(dir(), { recursive: true });
    if (!fs.existsSync(path.join(dir(), 'config.json'))) fs.writeFileSync(path.join(dir(), 'config.json'), JSON.stringify({ server: base, client_id: 'client-1' }));
    fs.writeFileSync(path.join(dir(), 'credentials.json'), JSON.stringify({ 'client-1': 'refresh-1' }));
  }
  const [out, err] = [[], []];
  const io = { out: (s) => out.push(s), err: (s) => err.push(s), tty: stdin === undefined, stdin: async () => stdin ?? '', ask: async () => deps.paste?.(err.join('\n')) };
  const code = await main(argv, { env: { HOME: home, FXAGENT_TOKEN_STORE: 'file', ...env }, io, google, pollMs: 1, sleep: async () => {}, ...deps });
  return { code, out: out.join('\n'), err: err.join('\n') };
}
const last = () => calls.at(-1);

test('login: PKCE, a loopback redirect, and the refresh token in a file that only the owner reads', async () => {
  await run(['config', 'set', 'server', `${base}/some/path`], { signed: false });
  await run(['config', 'set', 'client_id', 'client-1'], { signed: false });
  let sent;
  const open = async (url) => {
    sent = new URL(url).searchParams;
    const back = sent.get('redirect_uri');
    assert.equal((await fetch(`${back}?code=evil&state=wrong`)).status, 404); // another page cannot end the wait
    await fetch(`${back}?code=code-1&state=${sent.get('state')}`);
  };
  const r = await run(['login'], { signed: false, open });
  assert.equal(r.code, 0, r.err);
  assert.match(r.out, /Signed in as lead@example.com/);
  const form = forms[0][1];
  assert.deepEqual([form.code, form.grant_type, form.redirect_uri], ['code-1', 'authorization_code', sent.get('redirect_uri')]);
  assert.match(form.redirect_uri, /^http:\/\/127\.0\.0\.1:\d+\/callback$/);
  assert.equal(createHash('sha256').update(form.code_verifier).digest('base64url'), sent.get('code_challenge'));
  assert.equal(sent.get('code_challenge_method'), 'S256');
  const file = path.join(dir(), 'credentials.json');
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.deepEqual(JSON.parse(fs.readFileSync(file)), { 'client-1': 'refresh-1' });
  assert.ok(!fs.readFileSync(path.join(dir(), 'config.json'), 'utf8').includes('refresh-1'));
});

test('login --no-browser reads the pasted address, and refuses one with another state', async () => {
  const stateIn = (shown) => new URL(shown.match(/https:\S+/)[0]).searchParams.get('state');
  const ok = await run(['login', '--no-browser'], { paste: (shown) => `http://127.0.0.1:8085/callback?code=c2&state=${stateIn(shown)}` });
  assert.equal(ok.code, 0, ok.err);
  assert.equal(forms[0][1].code, 'c2');
  const no = await run(['login', '--no-browser'], { paste: () => 'http://127.0.0.1:8085/callback?code=c2&state=other' });
  assert.equal(no.code, 3);
  assert.equal(forms.length, 1);
});

test('login ends with 3 when Google refuses, and 2 with no client ID', async () => {
  token = () => [400, { error: 'invalid_grant' }];
  const r = await run(['login'], { open: (url) => fetch(`${new URL(url).searchParams.get('redirect_uri')}?code=c&state=${new URL(url).searchParams.get('state')}`) });
  assert.equal(r.code, 3);
  assert.equal((await run(['login'], { signed: false, env: { HOME: fs.mkdtempSync(path.join(os.tmpdir(), 'fxagent-test-')) } })).code, 2);
});

test('logout revokes the token and deletes it, also when Google does not answer', async () => {
  assert.equal((await run(['logout'])).out, 'Signed out.');
  assert.deepEqual(forms, [['/revoke', { token: 'refresh-1' }]]);
  assert.ok(!fs.existsSync(path.join(dir(), 'credentials.json')));
  token = () => [500, {}];
  assert.match((await run(['logout'])).out, /did not revoke/);
  assert.ok(!fs.existsSync(path.join(dir(), 'credentials.json')));
});

test('a keychain gets the token on stdin, never in the arguments', { skip: process.platform === 'win32' }, () => {
  const bin = fs.mkdtempSync(path.join(os.tmpdir(), 'fxagent-test-'));
  const log = path.join(bin, 'log');
  fs.writeFileSync(path.join(bin, 'secret-tool'), `#!/bin/sh\necho "args $*" >> ${log}\ncase "$1" in store) cat > ${bin}/kept ;; lookup) cat ${bin}/kept ;; clear) rm ${bin}/kept ;; esac\n`, { mode: 0o755 });
  const store = tokenStore({ HOME: home, PATH: `${bin}:/usr/bin:/bin` }, 'client-1', 'linux');
  assert.equal(store.set('refresh-9'), 'keychain');
  assert.equal(store.get(), 'refresh-9');
  assert.ok(!fs.readFileSync(log, 'utf8').includes('refresh-9'));
  store.remove();
  assert.equal(store.get(), null);
});

test('with no sign-in, or one that ended, a command ends with 3 and sends nothing', async () => {
  fs.mkdirSync(dir(), { recursive: true });
  fs.writeFileSync(path.join(dir(), 'config.json'), JSON.stringify({ server: base, client_id: 'client-1' }));
  assert.equal((await run(['whoami'], { signed: false })).code, 3);
  token = () => [400, { error: 'invalid_grant' }];
  const r = await run(['whoami']);
  assert.equal(r.code, 3);
  assert.match(r.err, /fxagent login/);
  assert.equal(calls.length, 0);
});

test('the server is https, or this machine', () => {
  assert.equal(serverUrl('https://dash.example.com/x?y'), 'https://dash.example.com');
  assert.equal(serverUrl('http://localhost:4000'), 'http://localhost:4000');
  for (const bad of ['http://dash.example.com', 'dash.example.com', 'ftp://localhost', 'https://a:b@dash.example.com']) assert.throws(() => serverUrl(bad), { code: 2 });
});

test("the proxy's sign-in redirect is not followed, and its refusal is 4", async () => {
  answers['GET /api/team-admin'] = { status: 302, body: 'x', headers: { Location: `${base}/elsewhere` } };
  assert.equal((await run(['whoami'])).code, 3);
  assert.equal(calls.length, 1);
  answers['GET /api/team-admin'] = { status: 403, body: '<html>no</html>' };
  assert.equal((await run(['whoami'])).code, 4);
});

test("the server's refusal is shown as it is", async () => {
  answers['GET /api/team-admin'] = { status: 400, body: { error: 'base: not the base branch' } };
  const r = await run(['whoami', '--json']);
  assert.deepEqual([r.code, JSON.parse(r.err)], [1, { error: 'base: not the base branch', code: 1 }]);
});

test('no control character of the server reaches the terminal', () => {
  assert.equal(clean('a\x1b[31mb\x1b]0;title\x07‮c\r\nd\te'), 'ab]0;titlec\nd\te');
});

test('the command line: an unknown command, a flag of another command and a missing argument are 2; help and version are 0', async () => {
  for (const argv of [['nope'], ['config', 'nope'], ['proxy'], ['proxy', 'agent-abcd12', 'x'], ['proxy', '../x'], ['whoami', '--no-browser'], ['toString']]) {
    assert.equal((await run(argv)).code, 2, argv.join(' '));
  }
  assert.equal(calls.length, 0);
  assert.match((await run(['login', '--help'])).out, /--no-browser/);
  assert.match((await run(['--version'])).out, /^\d+\.\d+\.\d+$/);
});

test('config keeps the client secret out of the output', async () => {
  await run(['config', 'set', 'client_secret'], { stdin: 'not-a-real-value\n' });
  const r = await run(['config', 'get']);
  assert.match(r.out, /client_secret = \(set\)/);
  assert.ok(!r.out.includes('not-a-real-value'));
  assert.equal((await run(['config', 'set', 'color', 'x'])).code, 2);
});

test('proxy says why the gateway refused, with its exit code', async () => {
  for (const [status, code, why] of [[403, 4, /cannot use this sandbox/], [404, 1, /may have ended/], [302, 3, /fxagent login/], [503, 1, /status 503/]]) {
    answers['GET /d/agent-abcd12/ssh'] = { status, body: 'x' };
    const r = await run(['proxy', 'agent-abcd12']);
    assert.deepEqual([r.code, why.test(r.err), r.out], [code, true, ''], r.err);
  }
});

test('up sends only the public key, waits for the sandbox, and the next command uses it', async () => {
  const row = (state, more) => ({ body: { sandboxes: [{ name: 'agent-abcd12', team: 'fxa', state, idle_seconds: 1800, ...more }] } });
  answers['POST /api/sandboxes'] = { ok: true, name: 'agent-abcd12' };
  answers['GET /api/sandboxes'] = [row('starting'), { status: 502, body: { error: 'x' } }, row('active', { expires: 4e9 })];
  const r = await run(['up', '--team', 'fxa']);
  assert.equal(r.code, 0, r.err);
  assert.match(r.out, /^agent-abcd12 is up until .* 30 minutes without use/);
  const sent = calls.find((x) => x.method === 'POST').body;
  assert.equal(sent.team, 'fxa');
  assert.match(sent.key, /^ssh-ed25519 \S{68} fxagent$/);
  const key = path.join(dir(), 'sandboxes', 'agent-abcd12', 'id_ed25519');
  assert.equal(fs.statSync(key).mode & 0o777, 0o600);
  assert.deepEqual(fs.readdirSync(path.join(dir(), 'sandboxes')), ['agent-abcd12']);
  assert.match((await run(['status'])).out, /^agent-abcd12 fxa active until \S+( [AP]M)?$/);
  answers['POST /api/sandboxes/agent-abcd12/down'] = { ok: true };
  const d = await run(['down', '--force']);
  assert.equal(d.code, 0, d.err);
  assert.equal(last().url, '/api/sandboxes/agent-abcd12/down');
  assert.ok(!fs.existsSync(key));
  assert.equal((await run(['sync'])).code, 2);
});

test('up says why it was refused or did not start, and keeps no key of a refused one', async () => {
  assert.equal((await run(['up'])).code, 2);
  answers['POST /api/sandboxes'] = { status: 403, body: { error: 'your account cannot start a sandbox' } };
  assert.equal((await run(['up', '--team', 'fxa'])).code, 4);
  assert.deepEqual(fs.readdirSync(path.join(dir(), 'sandboxes')), []);
  answers['POST /api/sandboxes'] = { ok: true, name: '../../x' };
  assert.equal((await run(['up', '--team', 'fxa'])).code, 1);
  answers['POST /api/sandboxes'] = { ok: true, name: 'agent-abcd12' };
  answers['GET /api/sandboxes'] = { sandboxes: [{ name: 'agent-abcd12', state: 'failed', why: 'no zone has room' }] };
  assert.match((await run(['up', '--team', 'fxa'])).err, /did not start: no zone has room/);
});
