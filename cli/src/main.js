import fs from 'node:fs';
import { parseArgs } from 'node:util';
import { api } from './api.js';
import { ask, GOOGLE, idTokens, login, logout } from './auth.js';
import { EXIT, Fail, KEYS, loadConfig, saveConfig, serverUrl, TEAM, tokenStore } from './config.js';
import { proxy } from './proxy.js';

const VERSION = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version;
const str = (help) => ({ type: 'string', help });
const bool = (help) => ({ type: 'boolean', help });
const GLOBAL = {
  server: str("the dashboard's URL (FXAGENT_SERVER)"),
  json: bool('machine output: one JSON object'),
  verbose: { ...bool('print each request'), short: 'v' },
  help: { ...bool('show help'), short: 'h' },
  version: bool('show the version'),
};
// Each command: its arguments, one line of help, its own flags, and what it runs.
const COMMANDS = {
  login: { help: 'sign in with Google', flags: { 'no-browser': bool('print the address, and paste the answer') }, run: cmdLogin },
  logout: { help: 'revoke the sign-in and delete it', run: cmdLogout },
  whoami: { help: 'the account you are signed in with', run: cmdWhoami },
  proxy: { args: '<sandbox>', help: "for ssh's ProxyCommand: a connection to the sandbox's ssh server", run: cmdProxy },
  'config get': { args: '[<key>]', help: `a saved setting: ${KEYS.join(', ')}`, run: cmdConfigGet },
  'config set': { args: '<key> [<value>]', help: 'save a setting; with no value it reads stdin', run: cmdConfigSet },
};

// Text from the server can hold an agent's words: no control character of it reaches the terminal.
const ESCAPES = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
const CONTROL = /[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/g;
export const clean = (s) => String(s ?? '').replace(/\r\n/g, '\n').replace(ESCAPES, '').replace(CONTROL, '');
const line = (s) => clean(s).replace(/\s+/g, ' ').trim();
function bad(m) {
  throw new Fail(m, EXIT.usage);
}

async function cmdLogin(c) {
  const r = await login({ cfg: c.cfg, store: c.store(), google: c.google, browser: !c.flags['no-browser'], io: c.io, open: c.open });
  c.print({ email: r.email, stored: r.where }, `Signed in as ${line(r.email)}. The sign-in is kept in ${r.where === 'keychain' ? "this machine's keychain" : r.where}.`);
}
async function cmdLogout(c) {
  const out = await logout({ store: c.store(), google: c.google });
  c.print({ ok: true, message: out }, out);
}
async function cmdWhoami(c) {
  const w = await api({ ...c.remote(), log: c.log })('/api/team-admin');
  if (!w.user) throw new Fail('the server did not see a signed user: is it behind the sign-in proxy?', EXIT.signin);
  c.print({ user: w.user }, line(w.user));
}
function cmdProxy(c, [key]) {
  if (!/^agent-[a-z0-9]{4,12}$/.test(key)) bad('a sandbox looks like agent-abc123');
  return proxy({ ...c.remote(), key, ...c.pipe });
}

const shown = (k, v) => (k === 'client_secret' && v ? '(set)' : v || '');
function cmdConfigGet(c, [key]) {
  if (key && !KEYS.includes(key)) bad(`a setting is one of ${KEYS.join(', ')}`);
  const keys = key ? [key] : KEYS;
  c.print(Object.fromEntries(keys.map((k) => [k, shown(k, c.saved[k]) || null])), key ? shown(key, c.saved[key]) : keys.map((k) => `${k} = ${shown(k, c.saved[k])}`).join('\n'));
}
async function cmdConfigSet(c, [key, value]) {
  if (!KEYS.includes(key)) bad(`a setting is one of ${KEYS.join(', ')}`);
  let v = (value ?? (await c.io.stdin())).trim();
  if (!v) bad(`give a value for ${key}`);
  if (key === 'server') v = serverUrl(v);
  if (key === 'team' && !TEAM.test(v)) bad(`${v} is not a team name`);
  saveConfig(c.env, { ...c.saved, [key]: v });
  c.print({ [key]: shown(key, v) }, `Saved ${key}.`);
}

function helpText(name) {
  const flags = (o) => Object.entries(o).map(([k, v]) => `  ${`${v.short ? `-${v.short}, ` : ''}--${k}${v.type === 'string' ? ' <value>' : ''}`.padEnd(28)}${v.help}`).join('\n');
  const cmd = COMMANDS[name];
  if (cmd) return `fxagent ${name}${cmd.args ? ` ${cmd.args}` : ''}\n  ${cmd.help}\n${cmd.flags ? `\nFlags:\n${flags(cmd.flags)}\n` : ''}\nGlobal flags:\n${flags(GLOBAL)}`;
  const rows = Object.entries(COMMANDS).map(([k, v]) => `  ${`${k}${v.args ? ` ${v.args}` : ''}`.padEnd(30)}${v.help}`);
  return ["fxagent: a sandbox for your team's repo", '', 'Commands:', ...rows, '', 'Global flags:', flags(GLOBAL), '',
    'Exit codes: 0 done, 1 error, 2 bad usage, 3 not signed in, 4 no access.'].join('\n');
}

function parse(argv) {
  const all = Object.assign({}, GLOBAL, ...Object.values(COMMANDS).map((x) => x.flags || {}));
  const options = Object.fromEntries(Object.entries(all).map(([k, { help, ...o }]) => [k, o]));
  let p;
  try {
    p = parseArgs({ args: argv, options, allowPositionals: true });
  } catch (e) {
    bad(e.message.split('. ')[0]);
  }
  const { values: flags, positionals: pos } = p;
  const name = [pos.slice(0, 2).join(' '), pos[0]].find((n) => Object.hasOwn(COMMANDS, n ?? ''));
  if (flags.help || flags.version || !pos.length) return { name, flags, help: true };
  if (!name) bad(`unknown command: ${pos.slice(0, 2).join(' ')}. See fxagent --help`);
  const args = pos.slice(name.split(' ').length);
  const cmd = COMMANDS[name];
  const wants = (cmd.args || '').split(' ').filter(Boolean);
  if (args.length < wants.filter((a) => a.startsWith('<')).length || args.length > wants.length) bad(`usage: fxagent ${name} ${cmd.args || ''}`.trim());
  for (const k of Object.keys(flags)) if (!Object.hasOwn(GLOBAL, k) && !Object.hasOwn(cmd.flags || {}, k)) bad(`${name} has no --${k}`);
  return { name, flags, args };
}

const terminal = {
  out: (s) => process.stdout.write(`${s}\n`),
  err: (s) => process.stderr.write(`${s}\n`),
  ask,
  async stdin() {
    let s = '';
    process.stdin.setEncoding('utf8');
    for await (const x of process.stdin) s += x;
    return s;
  },
};

// The second argument is what a test replaces.
export async function main(argv, { env = process.env, io = terminal, google = GOOGLE, open, pipe } = {}) {
  const json = argv.includes('--json');
  try {
    const p = parse(argv);
    if (p.help) {
      io.out(p.flags.version ? VERSION : helpText(p.name));
      return EXIT.ok;
    }
    const saved = loadConfig(env);
    // cfg has the environment's client ID; saved is what a command writes back.
    const cfg = { ...saved, client_id: env.FXAGENT_CLIENT_ID || saved.client_id };
    const store = () => tokenStore(env, cfg.client_id || 'default');
    const c = {
      env, io, google, open, pipe, cfg, saved, store, flags: p.flags,
      log: p.flags.verbose ? io.err : undefined,
      print: (obj, human) => void io.out(json ? JSON.stringify(obj) : human),
      remote() {
        const server = p.flags.server || env.FXAGENT_SERVER || saved.server;
        if (!server) bad('no server: run fxagent config set server <url> (your operator has it)');
        return { server: serverUrl(server), idToken: idTokens({ cfg, store: store(), google }) };
      },
    };
    return (await COMMANDS[p.name].run(c, p.args)) ?? EXIT.ok;
  } catch (e) {
    const code = e instanceof Fail ? e.code : EXIT.error;
    const m = clean(e instanceof Fail ? e.message : `unexpected error: ${e.message}`);
    io.err(json ? JSON.stringify({ error: m, code }) : `fxagent: ${m}`);
    return code;
  }
}
