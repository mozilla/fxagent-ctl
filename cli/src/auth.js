import { spawn } from 'node:child_process';
import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import http from 'node:http';
import readline from 'node:readline/promises';
import { EXIT, Fail } from './config.js';

export const GOOGLE = {
  auth: 'https://accounts.google.com/o/oauth2/v2/auth',
  token: 'https://oauth2.googleapis.com/token',
  revoke: 'https://oauth2.googleapis.com/revoke',
};
const SIGN_IN = 'not signed in: run fxa-agent login';

export function claims(idToken) {
  try {
    return JSON.parse(Buffer.from(idToken.split('.')[1], 'base64url').toString());
  } catch {
    return {};
  }
}

async function post(url, form) {
  let res;
  try {
    res = await fetch(url, { method: 'POST', body: new URLSearchParams(form), signal: AbortSignal.timeout(30_000), redirect: 'error' });
  } catch {
    throw new Fail('Google did not answer; try again');
  }
  return { status: res.status, body: await res.json().catch(() => ({})) };
}

const client = (cfg) => {
  if (!cfg.client_id) throw new Fail('no OAuth client: run fxa-agent config set client_id <id> (your operator has it)', EXIT.usage);
  // Google asks for a desktop client's secret too, though it protects nothing: PKCE does.
  return { client_id: cfg.client_id, ...(cfg.client_secret ? { client_secret: cfg.client_secret } : {}) };
};

const same = (a, b) => a.length === b.length && timingSafeEqual(Buffer.from(a), Buffer.from(b));

// The code in the URL that Google sent the browser to.
function codeOf(params, state) {
  if (params.get('error')) throw new Fail(`Google refused the sign-in: ${params.get('error')}`, EXIT.signin);
  if (!same(params.get('state') || '', state)) throw new Fail('the sign-in answer is not for this request; run login again', EXIT.signin);
  if (!params.get('code')) throw new Fail('the sign-in answer has no code; run login again', EXIT.signin);
  return params.get('code');
}

// Wait on loopback for the browser. Only /callback with our state ends the wait, so another page cannot end it.
function listen(state) {
  let done, failed;
  const code = new Promise((ok, no) => ([done, failed] = [ok, no]));
  code.catch(() => {});
  const server = http.createServer((req, res) => {
    const u = new URL(req.url, 'http://127.0.0.1');
    if (u.pathname !== '/callback' || !same(u.searchParams.get('state') || '', state)) return void res.writeHead(404).end();
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8', Connection: 'close' });
    try {
      done(codeOf(u.searchParams, state));
      res.end('You are signed in. Close this page and go back to the terminal.');
    } catch (e) {
      failed(e);
      res.end('The sign-in did not work. Go back to the terminal.');
    }
  });
  return new Promise((ok, no) => {
    server.on('error', no);
    server.listen(0, '127.0.0.1', () => ok({ port: server.address().port, code, close: () => server.close() }));
  });
}

function openBrowser(url) {
  const child = spawn(process.platform === 'darwin' ? 'open' : 'xdg-open', [url], { stdio: 'ignore', detached: true });
  child.on('error', () => {}); // the URL is on the screen too
  child.unref();
}

export async function login({ cfg, store, google, browser = true, io, open = openBrowser, waitMs = 300_000 }) {
  const id = client(cfg);
  const [verifier, state] = [randomBytes(48).toString('base64url'), randomBytes(24).toString('base64url')];
  const wait = browser ? await listen(state) : null;
  // With no browser here, nothing listens: the person copies the address of the page that does not load.
  const redirect_uri = `http://127.0.0.1:${wait ? wait.port : 8085}/callback`;
  const url = `${google.auth}?${new URLSearchParams({
    client_id: id.client_id, redirect_uri, state, response_type: 'code', scope: 'openid email', access_type: 'offline', prompt: 'consent',
    code_challenge: createHash('sha256').update(verifier).digest('base64url'), code_challenge_method: 'S256',
  })}`;
  let code, timer;
  try {
    if (wait) {
      io.err(`Sign in with Google in your browser. If it does not open, go to:\n${url}`);
      open(url);
      code = await Promise.race([wait.code, new Promise((_, no) => {
        timer = setTimeout(() => no(new Fail('no sign-in within 5 minutes; run login again', EXIT.signin)), waitMs);
      })]);
    } else {
      io.err(`Open this address in a browser and sign in:\n${url}\n\nThe last page does not load. Copy its whole address and paste it here.`);
      const pasted = (await io.ask('Address: ')).trim();
      code = /^https?:/.test(pasted) ? codeOf(new URL(pasted).searchParams, state) : pasted;
      if (!code) throw new Fail('no address given', EXIT.signin);
    }
  } finally {
    clearTimeout(timer);
    wait?.close();
  }
  const r = await post(google.token, { ...id, code, code_verifier: verifier, redirect_uri, grant_type: 'authorization_code' });
  if (r.status !== 200 || !r.body.refresh_token || !r.body.id_token) {
    throw new Fail(`Google did not accept the sign-in: ${r.body.error_description || r.body.error || `status ${r.status}`}`, EXIT.signin);
  }
  return { email: claims(r.body.id_token).email, where: store.set(r.body.refresh_token) };
}

// A function that answers a fresh ID token. It lives in this process only.
export function idTokens({ cfg, store, google }) {
  let token = null;
  return async () => {
    if (token && claims(token).exp * 1000 - Date.now() > 60_000) return token;
    const refresh_token = store.get();
    if (!refresh_token) throw new Fail(SIGN_IN, EXIT.signin);
    const r = await post(google.token, { ...client(cfg), refresh_token, grant_type: 'refresh_token' });
    if (r.status === 400 || r.status === 401) throw new Fail(`the sign-in ended (${r.body.error || r.status}): run fxa-agent login`, EXIT.signin);
    if (r.status !== 200 || !r.body.id_token) throw new Fail(`Google did not give a token (status ${r.status}); try again`);
    return (token = r.body.id_token);
  };
}

export async function logout({ store, google }) {
  const token = store.get();
  if (!token) return 'You were not signed in.';
  // The local copy goes first: a failed revoke must not leave the token here.
  store.remove();
  const ok = await post(google.revoke, { token }).then((r) => r.status === 200 || r.body.error === 'invalid_token', () => false);
  return ok ? 'Signed out.' : 'Signed out here, but Google did not revoke the token. Remove the app at https://myaccount.google.com/permissions.';
}

export async function ask(question) {
  const rl = readline.createInterface({ input: process.stdin, output: process.stderr });
  try {
    return await rl.question(question);
  } finally {
    rl.close();
  }
}
