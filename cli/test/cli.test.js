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
const GOAL = {
  id: 'g-7', team: 'fxa', state: 'queued', why: null, asker: 'lead@example.com', text: 'Fix the flaky test', until: 'merged', repos: ['mozilla/fxa'], pr_url: null, jira: null,
  mode: 'pr', round: null, rounds: { review: 1, admin: 0, rebase: 0 }, rounds_max: 3, session: null, cost_usd: null, max_usd: 10, created: 1, ended: null,
};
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
  home = fs.mkdtempSync(path.join(os.tmpdir(), 'fxa-agent-test-'));
  [calls, forms] = [[], []];
  token = () => [200, { id_token: jwt(), refresh_token: 'refresh-1' }];
  answers = {
    'GET /api/team-admin': { user: 'lead@example.com', admin: false, teams: ['fxa'] },
    'POST /api/teams/fxa/goals': GOAL,
    'GET /api/goals/g-7': { ...GOAL, report: 'All done' },
  };
});

const dir = () => path.join(home, '.config', 'fxa-agent');
async function run(argv, { signed = true, stdin, env = {}, ...deps } = {}) {
  if (signed) {
    fs.mkdirSync(dir(), { recursive: true });
    if (!fs.existsSync(path.join(dir(), 'config.json'))) fs.writeFileSync(path.join(dir(), 'config.json'), JSON.stringify({ server: base, client_id: 'client-1' }));
    fs.writeFileSync(path.join(dir(), 'credentials.json'), JSON.stringify({ 'client-1': 'refresh-1' }));
  }
  const [out, err] = [[], []];
  const io = { out: (s) => out.push(s), err: (s) => err.push(s), tty: stdin === undefined, stdin: async () => stdin ?? '', ask: async () => deps.paste?.(err.join('\n')) };
  const code = await main(argv, { env: { HOME: home, FXA_AGENT_TOKEN_STORE: 'file', ...env }, io, google, pollMs: 1, sleep: async () => {}, ...deps });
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
  assert.equal((await run(['login'], { signed: false, env: { HOME: fs.mkdtempSync(path.join(os.tmpdir(), 'fxa-agent-test-')) } })).code, 2);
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
  const bin = fs.mkdtempSync(path.join(os.tmpdir(), 'fxa-agent-test-'));
  const log = path.join(bin, 'log');
  fs.writeFileSync(path.join(bin, 'secret-tool'), `#!/bin/sh\necho "args $*" >> ${log}\ncase "$1" in store) cat > ${bin}/kept ;; lookup) cat ${bin}/kept ;; clear) rm ${bin}/kept ;; esac\n`, { mode: 0o755 });
  const store = tokenStore({ HOME: home, PATH: `${bin}:/usr/bin:/bin` }, 'client-1', 'linux');
  assert.equal(store.set('refresh-9'), 'keychain');
  assert.equal(store.get(), 'refresh-9');
  assert.ok(!fs.readFileSync(log, 'utf8').includes('refresh-9'));
  store.remove();
  assert.equal(store.get(), null);
});

test('each request has the ID token, and one command gets one token', async () => {
  const r = await run(['goal', 'start', 'Fix it']);
  assert.equal(r.code, 0, r.err);
  assert.equal(calls.length, 2); // the only team, then the goal
  assert.match(last().auth, /^Bearer h\./);
  assert.equal(forms.length, 1);
});

test('with no sign-in, or one that ended, a command ends with 3 and sends nothing', async () => {
  fs.mkdirSync(dir(), { recursive: true });
  fs.writeFileSync(path.join(dir(), 'config.json'), JSON.stringify({ server: base, client_id: 'client-1' }));
  assert.equal((await run(['whoami'], { signed: false })).code, 3);
  token = () => [400, { error: 'invalid_grant' }];
  const r = await run(['whoami']);
  assert.equal(r.code, 3);
  assert.match(r.err, /fxa-agent login/);
  assert.equal(calls.length, 0);
});

test('the server is https, or this machine', () => {
  assert.equal(serverUrl('https://dash.example.com/x?y'), 'https://dash.example.com');
  assert.equal(serverUrl('http://localhost:4000'), 'http://localhost:4000');
  for (const bad of ['http://dash.example.com', 'dash.example.com', 'ftp://localhost', 'https://a:b@dash.example.com']) assert.throws(() => serverUrl(bad), { code: 2 });
});

test("the proxy's sign-in redirect is not followed, and its refusal is 4", async () => {
  answers['GET /api/team-admin'] = { status: 302, body: 'x', headers: { Location: `${base}/api/goals/g-7` } };
  assert.equal((await run(['whoami'])).code, 3);
  assert.equal(calls.length, 1);
  answers['GET /api/team-admin'] = { status: 403, body: '<html>no</html>' };
  assert.equal((await run(['whoami'])).code, 4);
});

test('the team: the flag, then the environment, then the saved one, then the only one; never a guess', async () => {
  const teamOf = async (argv, env) => {
    const r = await run(['goal', 'list', ...argv], { env });
    return r.code === 0 ? new URL(last().url, base).searchParams.get('team') : r.code;
  };
  answers['GET /api/goals'] = { goals: [] };
  assert.equal(await teamOf([]), 'fxa');
  answers['GET /api/team-admin'] = { user: 'lead@example.com', admin: false, teams: ['crew', 'fxa'] };
  const r = await run(['goal', 'list']);
  assert.equal(r.code, 2);
  assert.match(r.err, /crew, fxa/);
  assert.equal((await run(['team', 'use', 'crew'])).code, 0);
  assert.equal(await teamOf([]), 'crew');
  assert.equal(await teamOf([], { FXA_AGENT_TEAM: 'envteam' }), 'envteam');
  assert.equal(await teamOf(['--team', 'fxa'], { FXA_AGENT_TEAM: 'envteam' }), 'fxa');
  assert.equal(await teamOf(['--team', '../x']), 2);
  assert.match((await run(['teams'])).out, /\* crew\n {2}fxa/);
});

test('team use refuses a team that the person does not admin', async () => {
  const r = await run(['team', 'use', 'other']);
  assert.equal(r.code, 4);
  assert.equal(JSON.parse(fs.readFileSync(path.join(dir(), 'config.json'))).team, undefined);
});

test('goal start sends every flag, and a key that makes a retry safe', async () => {
  answers['POST /api/teams/fxa/goals'] = ['drop', GOAL];
  const r = await run(['goal', 'start', 'Fix it', '--team', 'fxa', '--repo', 'mozilla/fxa', '--base', 'main', '--pr', 'https://github.com/mozilla/fxa/pull/1', '--jira', 'ABC-1', '--until', 'green',
    '--ready', '--reviewer', 'a', '--reviewer', 'b', '--rounds', '2', '--max-usd', '4.50', '--runtime', 'codex', '--mcp', 'jira, github', '--no-pr', '-q']);
  assert.deepEqual([r.code, r.out], [0, 'g-7']);
  const { key, ...goal } = last().body.goal;
  assert.deepEqual(goal, { text: 'Fix it', repos: ['mozilla/fxa'], base: 'main', pr: 'https://github.com/mozilla/fxa/pull/1', jira: 'ABC-1', until: 'green', ready: true, reviewers: ['a', 'b'], rounds: 2, max_usd: 4.5, runtime: 'codex', no_pr: true, mcp: ['jira', 'github'] });
  assert.equal(calls.length, 2);
  assert.equal(calls[0].body.goal.key, key);
  assert.match(key, /^[0-9a-f-]{36}$/);
  await run(['goal', 'start', 'x', '--team', 'fxa', '--mcp', 'none', '--idempotency-key', 'k-1']);
  assert.deepEqual([last().body.goal.mcp, last().body.goal.key], [[], 'k-1']);
});

test('the text is the argument, a file or stdin', async () => {
  const file = path.join(home, 'goal.md');
  fs.writeFileSync(file, 'From a file');
  await run(['goal', 'start', '--team', 'fxa', '-f', file]);
  assert.equal(last().body.goal.text, 'From a file');
  await run(['goal', 'start', '--team', 'fxa'], { stdin: 'From stdin' });
  assert.equal(last().body.goal.text, 'From stdin');
  const n = calls.length;
  assert.equal((await run(['goal', 'start', 'x', '--team', 'fxa', '-f', file])).code, 2);
  assert.equal((await run(['goal', 'start', '--team', 'fxa'], { stdin: ' \n' })).code, 2);
  assert.equal((await run(['goal', 'start', '--team', 'fxa'])).code, 2);
  assert.equal(calls.length, n);
});

test('--dry-run says what would start', async () => {
  answers['POST /api/teams/fxa/goals'] = { team: 'fxa', dry_run: true, config: { repos: ['mozilla/fxa'], mode: 'pr', draft: true, max_usd: 10 }, goal: { until: 'merged', rounds: 3 } };
  const r = await run(['goal', 'start', 'x', '--team', 'fxa', '--dry-run']);
  assert.equal(last().body.dry_run, true);
  assert.match(r.out, /Nothing started[\s\S]*a draft PR, until merged[\s\S]*\$10/);
});

test('the actions send their verb and text', async () => {
  for (const [argv, url, body] of [
    [['reply', 'g-7', 'Use "x"'], 'reply', { text: 'Use "x"' }], [['interrupt', 'g-7'], 'interrupt', {}], [['stop', 'g-7'], 'stop', {}], [['resume', 'g-7'], 'resume', {}],
    [['resume', 'g-7', 'Go on'], 'resume', { text: 'Go on' }], [['round', 'g-7', '--ci'], 'round', { kind: 'ci' }], [['ready', 'g-7'], 'ready', {}],
  ]) {
    answers[`POST /api/goals/g-7/${url}`] = { ...GOAL, state: 'working' };
    const r = await run(['goal', ...argv]);
    assert.equal(r.code, 0, r.err);
    assert.deepEqual([last().url, last().body], [`/api/goals/g-7/${url}`, body]);
  }
  const n = calls.length;
  assert.equal((await run(['goal', 'round', 'g-7', '--ci', '--review'])).code, 2);
  assert.equal((await run(['goal', 'stop', '../teams'])).code, 2);
  assert.equal(calls.length, n);
});

test('a write that got no answer is not sent again when a second send is not safe', async () => {
  answers['POST /api/goals/g-7/reply'] = 'drop';
  assert.equal((await run(['goal', 'reply', 'g-7', 'x'])).code, 1);
  assert.equal(calls.length, 1);
});

test("the server's refusal is shown as it is", async () => {
  answers['POST /api/teams/fxa/goals'] = { status: 400, body: { error: 'base: not the base branch' } };
  const r = await run(['goal', 'start', 'x', '--team', 'fxa', '--json']);
  assert.deepEqual([r.code, JSON.parse(r.err)], [1, { error: 'base: not the base branch', code: 1 }]);
});

test('watch prints each message and state once, survives a lost request, and ends with the state as its exit code', async () => {
  const e = (n) => ({ at: n, key: 'agent-a1', role: 'assistant', text: `message ${n}` });
  const working = { ...GOAL, state: 'working' };
  const at = (goal, events, steps = []) => ({ goal, events, steps });
  answers['GET /api/goals/g-7/events'] = [at(GOAL, []), at(working, [e(1)], ['step a']), { status: 502, body: 'x' }, at(working, [e(1), e(2)], ['step a', 'step b']),
    at({ ...GOAL, state: 'needs-you', why: 'the round cap' }, [e(1), e(2)], ['step a', 'step b'])];
  const r = await run(['goal', 'watch', 'g-7']);
  assert.equal(r.code, 5);
  for (const s of ['message 1', 'message 2', 'step a', 'step b', '== working', 'the round cap']) assert.equal(r.out.split(s).length, 2, s);
  for (const [state, code] of [['merged', 0], ['done', 0], ['failed', 6], ['stopped', 6], ['closed', 6]]) {
    answers['GET /api/goals/g-7/events'] = at({ ...GOAL, state }, []);
    const j = await run(['goal', 'watch', 'g-7', '--json']);
    assert.equal(j.code, code, state);
    assert.equal(JSON.parse(j.out).goal.state, state);
  }
});

test('list, show, log and diff', async () => {
  answers['GET /api/goals'] = { goals: [{ ...GOAL, text: 'one\ntwo' }] };
  const l = await run(['goal', 'list', '--all-teams', '--mine', '--state', 'queued', '--state', 'working', '--limit', '5']);
  assert.equal(last().url, '/api/goals?limit=5&mine=1&state=queued%2Cworking');
  assert.match(l.out, /^ID .*TEAM .*\ng-7 +queued +fxa +1\/3 .*one two$/);
  assert.match((await run(['goal', 'show', 'g-7'])).out, /g-7 {2}queued[\s\S]*1 of 3 automatic[\s\S]*All done/);
  answers['GET /api/goals/g-7/events'] = { goal: GOAL, events: [{ at: 60, role: 'user', name: 'lead', text: 'Fix it' }, { at: 120, role: 'assistant', text: 'Done' }] };
  assert.equal((await run(['goal', 'log', 'g-7'])).out, '1970-01-01 00:01  lead\nFix it\n\n1970-01-01 00:02  agent\nDone\n');
  answers['GET /api/goals/g-7/diff'] = { diff: '+a\n' };
  assert.equal((await run(['goal', 'diff', 'g-7'])).out, '+a');
});

test('no control character of the server reaches the terminal', () => {
  assert.equal(clean('a\x1b[31mb\x1b]0;title\x07‮c\r\nd\te'), 'ab]0;titlec\nd\te');
});

test('the command line: an unknown command, a flag of another command and a missing argument are 2; help and version are 0', async () => {
  for (const argv of [['nope'], ['goal', 'nope'], ['goal', 'show'], ['goal', 'show', 'g-7', 'x'], ['whoami', '--watch'], ['goal', 'start', 'x', '--rounds', '-1'], ['goal', 'start', 'x', '--max-usd', 'ten'], ['toString']]) {
    assert.equal((await run(argv)).code, 2, argv.join(' '));
  }
  assert.equal(calls.length, 0);
  assert.match((await run(['goal', 'start', '--help'])).out, /--idempotency-key/);
  assert.match((await run(['--version'])).out, /^\d+\.\d+\.\d+$/);
});

test('config keeps the client secret out of the output', async () => {
  await run(['config', 'set', 'client_secret'], { stdin: 'not-a-real-value\n' });
  const r = await run(['config', 'get']);
  assert.match(r.out, /client_secret = \(set\)/);
  assert.ok(!r.out.includes('not-a-real-value'));
  assert.equal((await run(['config', 'set', 'color', 'x'])).code, 2);
});
