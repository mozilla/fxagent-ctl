import { spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { api } from './api.js';
import { ask, GOOGLE, idTokens, login, logout } from './auth.js';
import { EXIT, Fail, KEYS, loadConfig, saveConfig, serverUrl, TEAM, tokenStore } from './config.js';

const VERSION = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version;
const str = (help) => ({ type: 'string', help });
const list = (help) => ({ type: 'string', multiple: true, help });
const bool = (help) => ({ type: 'boolean', help });
const FILE = { file: { ...str('read the text from a file ("-" is stdin)'), short: 'f' } };
const GLOBAL = {
  team: str('the team for this command (FXA_AGENT_TEAM)'),
  server: str("the dashboard's URL (FXA_AGENT_SERVER)"),
  json: bool('machine output: one JSON object, or a JSON line for each event of watch'),
  quiet: { ...bool("print only the goal's id or the result"), short: 'q' },
  'no-color': bool('no color'),
  verbose: { ...bool('print each request'), short: 'v' },
  help: { ...bool('show help'), short: 'h' },
  version: bool('show the version'),
};
// Each command: its arguments, one line of help, its own flags, and what it runs.
const COMMANDS = {
  login: { help: 'sign in with Google', flags: { 'no-browser': bool('print the address, and paste the answer') }, run: cmdLogin },
  logout: { help: 'revoke the sign-in and delete it', run: cmdLogout },
  whoami: { help: 'your email and the teams you are an admin of', run: cmdWhoami },
  teams: { help: 'the teams you are an admin of', run: cmdTeams },
  'team use': { args: '<name>', help: 'save the default team', run: cmdTeamUse },
  'team show': { args: '[<name>]', help: "a team's repos, limits and state", run: cmdTeamShow },
  'goal start': {
    args: '[<text>]', help: 'start a goal; the text is the argument, a file, or stdin', run: cmdStart, flags: {
      ...FILE,
      repo: list("a work repo of the team, owner/name (default: the team's first; repeat with --no-pr)"),
      base: str("the branch the PR goes to: the team's own base only"),
      pr: str("work on this open PR of the team's repos"),
      jira: str('a ticket for context, such as ABC-123'),
      until: str('when the goal ends: pr, green or merged (default merged, 14 days at most)'),
      ready: bool('open a regular PR, not a draft'),
      reviewer: list('ask this GitHub login to review (repeat)'),
      rounds: str("the automatic rounds on the PR, at most the team's"),
      'max-usd': str("the cost limit of each session in USD, at most the team's"),
      runtime: str('claude or codex'),
      mcp: str("only these of the team's connectors: jira,github (none: no connector)"),
      'no-pr': bool('open no PR: the answer and the diff only'),
      watch: bool('follow the goal after the start'),
      'dry-run': bool('check the goal on the server and start nothing'),
      'idempotency-key': str('8 to 64 characters; the same key in 24 hours answers the same goal'),
    },
  },
  'goal list': {
    help: "the team's goals, newest first", run: cmdList, flags: {
      mine: bool('only the goals you started'), state: list('only this state (repeat)'),
      'all-teams': bool('every team you are an admin of'), limit: str('at most this many (default 20)'),
    },
  },
  'goal show': { args: '<id>', help: 'one goal: its state, PR, rounds, cost and last answer', run: cmdShow },
  'goal watch': { args: '<id>', help: 'follow a goal until it ends or needs a person', run: (c, [id]) => watch(c, goalId(id)) },
  'goal log': { args: '<id>', help: 'the conversation so far', flags: { steps: bool("the runner's last output too") }, run: cmdLog },
  'goal diff': { args: '<id>', help: "the runner's working diff, or the PR's", run: cmdDiff },
  'goal reply': { args: '<id> [<text>]', help: 'steer the agent, or answer its question', flags: FILE, run: (c, a) => act(c, 'reply', a, true) },
  'goal interrupt': { args: '<id>', help: 'stop the running turn and keep the work', run: (c, a) => act(c, 'interrupt', a) },
  'goal stop': { args: '<id>', help: 'stop the goal; its branch and PR stay', run: (c, a) => act(c, 'stop', a) },
  'goal resume': { args: '<id> [<text>]', help: 'start a goal again from its saved work', flags: FILE, run: (c, a) => act(c, 'resume', a, false) },
  'goal round': {
    args: '<id> [<text>]', help: 'one round on the PR now', run: (c, a) => act(c, 'round', a, false),
    flags: { ...FILE, ci: bool('fix the failing checks'), review: bool('act on the review comments'), rebase: bool('rebase on the base branch') },
  },
  'goal ready': { args: '<id>', help: 'mark the PR ready for review', run: (c, a) => act(c, 'ready', a) },
  'config get': { args: '[<key>]', help: `a saved setting: ${KEYS.join(', ')}`, run: cmdConfigGet },
  'config set': { args: '<key> [<value>]', help: 'save a setting; with no value it reads stdin', run: cmdConfigSet },
};

// Text from the server can hold an agent's or a reviewer's words: no control character of it reaches the terminal.
const ESCAPES = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
const CONTROL = /[\x00-\x08\x0b-\x1f\x7f-\x9f‪-‮⁦-⁩]/g;
export const clean = (s) => String(s ?? '').replace(/\r\n/g, '\n').replace(ESCAPES, '').replace(CONTROL, '');
const line = (s) => clean(s).replace(/\s+/g, ' ').trim();
const usage = (m) => new Fail(m, EXIT.usage);
function bad(m) {
  throw usage(m);
}

// ── Sign-in, teams and settings ──
async function cmdLogin(c) {
  const r = await login({ cfg: c.cfg, store: c.store(), google: c.google, browser: !c.flags['no-browser'], io: c.io, open: c.open });
  c.print({ email: r.email, stored: r.where }, `Signed in as ${line(r.email)}. The sign-in is kept in ${r.where === 'keychain' ? "this machine's keychain" : r.where}.`);
}
async function cmdLogout(c) {
  const out = await logout({ store: c.store(), google: c.google });
  c.print({ ok: true, message: out }, out);
}
async function me(c) {
  const w = await c.call('/api/team-admin');
  if (!w.user) throw new Fail('the server did not see a signed user: is it behind the sign-in proxy?', EXIT.signin);
  return w;
}
async function cmdWhoami(c) {
  const w = await me(c);
  c.print(w, `${line(w.user)}${w.admin ? ' (platform admin: every team)' : ''}\nTeams: ${w.teams.map(line).join(', ') || 'none'}`);
}
async function cmdTeams(c) {
  const w = await me(c);
  const def = c.env.FXA_AGENT_TEAM || c.saved.team || null;
  const rows = w.teams.map((t) => `${t === def ? '* ' : '  '}${line(t)}`);
  if (w.admin) rows.push('You are a platform admin: --team takes every team.');
  else if (!rows.length) rows.push('You are not an admin of a team.');
  c.print({ teams: w.teams, default: def }, rows.join('\n'));
}
async function cmdTeamUse(c, [name]) {
  if (!TEAM.test(name)) bad(`${name} is not a team name`);
  const w = await me(c);
  if (!w.teams.includes(name)) {
    if (!w.admin) throw new Fail(`you are not an admin of team ${name}. Your teams: ${w.teams.join(', ') || 'none'}`, EXIT.admin);
    await c.call(`/api/teams/${name}`); // a platform admin: the team must be there
  }
  saveConfig(c.env, { ...c.saved, team: name });
  c.print({ team: name }, `The default team is ${name}.`);
}
async function cmdTeamShow(c, [name]) {
  if (name && !TEAM.test(name)) bad(`${name} is not a team name`);
  const t = await c.call(`/api/teams/${name || (await team(c))}`);
  const work = (t.repos || []).filter((r) => r.role === 'work').map((r) => `${r.slug}${r.base ? ` (${r.base})` : ''}`);
  const view = { name: t.name, label: t.label, status: t.status, work_repos: work, connectors: t.mcp || [], pr: t.pr || {}, caps: t.caps || {} };
  const plain = (o) => Object.entries(o).filter(([, v]) => typeof v !== 'object').map(([k, v]) => `${k}=${v}`).join(', ') || 'the defaults';
  c.print(view, [
    `${line(t.label || t.name)} (${line(t.name)}), ${line(t.status)}`,
    `Work repos: ${line(work.join(', '))}`,
    `Connectors: ${line(view.connectors.join(', ')) || 'none'}`,
    `PR rules: ${line(plain(view.pr))}`,
    `Limits: ${line(plain(view.caps))}`,
  ].join('\n'));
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

// --team, FXA_AGENT_TEAM, the saved team, or the only team. Never a guess between two.
async function team(c) {
  const t = c.flags.team || c.env.FXA_AGENT_TEAM || c.saved.team;
  if (t) return TEAM.test(t) ? t : bad(`${t} is not a team name`);
  const w = await me(c);
  if (w.teams.length === 1 && !w.admin) return w.teams[0];
  if (!w.teams.length && !w.admin) throw new Fail('you are not an admin of a team', EXIT.admin);
  return bad(`which team? Use --team <name>, or fxa-agent team use <name>.${w.teams.length ? ` Your teams: ${w.teams.join(', ')}` : ''}`);
}

// ── Goals ──
const goalId = (id) => (/^g-[1-9][0-9]{0,8}$/.test(id || '') ? id : bad('a goal id looks like g-12'));
const DONE = ['merged', 'done'];
const FAILED = ['failed', 'stopped', 'closed'];
function exitOf(state) {
  if (DONE.includes(state)) return EXIT.ok;
  if (state === 'needs-you') return EXIT.person;
  return FAILED.includes(state) ? EXIT.failed : null;
}

// The text: the argument, a file, stdin when it is piped, or the saved editor.
async function text(c, arg, must) {
  const f = c.flags.file;
  if (arg !== undefined && f !== undefined) bad('give the text as an argument or with -f, not both');
  let t = arg;
  if (f !== undefined && f !== '-') {
    try {
      t = fs.readFileSync(f, 'utf8');
    } catch (e) {
      bad(`cannot read ${f}: ${e.code}`);
    }
  } else if (f === '-' || (t === undefined && must && !c.io.tty)) t = await c.io.stdin();
  else if (t === undefined && must && c.saved.editor) t = edit(c.saved.editor);
  if (t === undefined && !must) return undefined;
  if (!t?.trim()) bad('give the text as an argument, with -f <file>, or on stdin');
  return t;
}
function edit(editor) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'fxa-agent-'));
  const file = path.join(dir, 'GOAL.md');
  try {
    fs.writeFileSync(file, '', { mode: 0o600 });
    const [cmd, ...args] = editor.split(/\s+/);
    if (spawnSync(cmd, [...args, file], { stdio: 'inherit' }).status !== 0) bad(`the editor ${cmd} ended with an error`);
    return fs.readFileSync(file, 'utf8');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
function number(c, flag, whole) {
  const v = c.flags[flag];
  if (v === undefined) return undefined;
  const ok = whole ? /^\d{1,4}$/.test(v) : /^\d{1,6}(\.\d{1,2})?$/.test(v);
  return ok ? Number(v) : bad(`--${flag} must be a ${whole ? 'whole ' : ''}number`);
}

async function cmdStart(c, [arg]) {
  const f = c.flags;
  if (f.watch && f['dry-run']) bad('--dry-run starts nothing, so there is nothing to --watch');
  let mcp;
  if (f.mcp !== undefined) mcp = f.mcp === 'none' ? [] : f.mcp.split(',').map((s) => s.trim()).filter(Boolean);
  const goal = {
    text: await text(c, arg, true), repos: f.repo, base: f.base, pr: f.pr, jira: f.jira, until: f.until, ready: f.ready, reviewers: f.reviewer,
    rounds: number(c, 'rounds', true), max_usd: number(c, 'max-usd'), runtime: f.runtime, no_pr: f['no-pr'], mcp, key: f['idempotency-key'] || randomUUID(),
  };
  // The key makes a second send answer the same goal.
  const g = await c.call(`/api/teams/${await team(c)}/goals`, { goal, ...(f['dry-run'] ? { dry_run: true } : {}) }, { again: true });
  if (f['dry-run']) {
    const r = g.config;
    const kind = r.draft ? 'a draft PR' : 'a regular PR';
    c.print(g, [
      'The goal is valid. Nothing started.',
      `Team ${line(g.team)}, ${line(r.repos.join(', '))}, ${r.mode === 'pr' ? `${kind}, until ${line(g.goal.until)}` : 'no PR'}`,
      `At most $${line(r.max_usd)} for each session, and ${line(g.goal.rounds)} automatic rounds`,
    ].join('\n'));
    return undefined;
  }
  c.print(g, f.quiet ? line(g.id) : `Started ${line(g.id)} on team ${line(g.team)}. Follow it with: fxa-agent goal watch ${line(g.id)}`);
  return f.watch ? watch(c, goalId(g.id)) : undefined;
}

function age(t) {
  const s = Math.max(0, Date.now() / 1000 - (t || Date.now() / 1000));
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  return s < 86400 ? `${Math.floor(s / 3600)}h` : `${Math.floor(s / 86400)}d`;
}

async function cmdList(c) {
  const limit = number(c, 'limit', true) ?? 20;
  const all = c.flags['all-teams'];
  if (limit < 1 || limit > 999) bad('--limit must be 1 to 999');
  if (all && c.flags.team) bad('use --team or --all-teams, not both');
  const q = new URLSearchParams({ limit });
  if (!all) q.set('team', await team(c));
  if (c.flags.mine) q.set('mine', '1');
  if (c.flags.state) q.set('state', c.flags.state.join(','));
  const out = await c.call(`/api/goals?${q}`);
  if (c.flags.quiet) return c.print(out, out.goals.map((g) => line(g.id)).join('\n'));
  if (!out.goals.length) return c.print(out, 'No goals.');
  const head = ['ID', 'STATE', ...(all ? ['TEAM'] : []), 'ROUNDS', 'AGE', 'PR', 'GOAL'];
  const rows = out.goals.map((g) => [g.id, g.state, ...(all ? [g.team] : []), `${g.rounds.review}/${g.rounds_max ?? '-'}`, age(g.created), g.pr_url || '-', line(g.text).slice(0, 60)].map(line));
  const w = head.map((h, i) => Math.max(h.length, ...rows.map((r) => r[i].length)));
  const fmt = (r) => r.map((x, i) => (i === r.length - 1 ? x : x.padEnd(w[i]))).join('  ');
  return c.print(out, [fmt(head), ...rows.map((r) => c.paint(r[1], fmt(r)))].join('\n'));
}

function showText(c, g) {
  const cost = g.cost_usd == null ? 'not known yet' : `$${Number(g.cost_usd).toFixed(2)}`;
  return [
    `${line(g.id)}  ${c.paint(g.state, line(g.state))}${g.round ? ` (${line(g.round)})` : ''}  team ${line(g.team)}`,
    g.why && `Why: ${line(g.why)}`,
    g.state === 'needs-you' && `Answer it: fxa-agent goal reply ${line(g.id)} "<your answer>"`,
    g.state === 'failed' && `Try again: fxa-agent goal resume ${line(g.id)}`,
    `Goal: ${line(g.text).slice(0, 300)}`,
    `Repos: ${line(g.repos.join(', '))}${g.jira ? `  Ticket: ${line(g.jira)}` : ''}`,
    g.pr_url && `PR: ${line(g.pr_url)}  until ${line(g.until)}`,
    `Rounds: ${g.rounds.review} of ${g.rounds_max ?? '-'} automatic, ${g.rounds.admin} admin, ${g.rounds.rebase} rebase`,
    `Cost: ${cost} (at most $${line(g.max_usd)} for each session)`,
    `Started by ${line(g.asker)}, ${age(g.created)} ago`,
    g.report && `\n${clean(g.report)}`,
  ].filter(Boolean).join('\n');
}
async function cmdShow(c, [id]) {
  const g = await c.call(`/api/goals/${goalId(id)}`);
  c.print(g, c.flags.quiet ? line(g.state) : showText(c, g));
}

const eventText = (e) => {
  const who = ['assistant', 'agent'].includes(e.role) ? 'agent' : e.role === 'host' ? 'host' : e.name || 'admin';
  return `${new Date((e.at || 0) * 1000).toISOString().slice(0, 16).replace('T', ' ')}  ${line(who)}\n${clean(e.text).trim()}\n`;
};
async function cmdLog(c, [id]) {
  const r = await c.call(`/api/goals/${goalId(id)}/events${c.flags.steps ? '?steps=1' : ''}`);
  const steps = r.steps ? ["The runner's last output:", ...r.steps.map(clean)] : [];
  c.print(r, [...r.events.map(eventText), ...steps].join('\n') || 'Nothing yet.');
}
async function cmdDiff(c, [id]) {
  const r = await c.call(`/api/goals/${goalId(id)}/diff`);
  c.print(r, clean(r.diff).trimEnd() || 'No change yet.');
}

const SAID = {
  reply: 'The agent has your message.', interrupt: 'The turn stopped. The work is kept.', stop: 'Stopped. The branch and the PR stay.',
  resume: 'Started again.', round: 'The round is queued.', ready: 'The PR is ready for review.',
};
// must: the verb needs a text (true), may have one (false), or takes none (undefined).
async function act(c, verb, [id, arg], must) {
  goalId(id);
  const body = must === undefined ? {} : { text: await text(c, arg, must) };
  if (verb === 'round') {
    const kinds = ['ci', 'review', 'rebase'].filter((k) => c.flags[k]);
    if (kinds.length > 1) bad('use one of --ci, --review and --rebase');
    [body.kind] = kinds;
  }
  const g = await c.call(`/api/goals/${id}/${verb}`, body);
  c.print(g, c.flags.quiet ? line(g.id) : `${line(g.id)}: ${SAID[verb]} It is now ${line(g.state)}.`);
}

// Follow a goal: each new message and state, until it ends or needs a person. Ctrl-C stops the watch, not the goal.
async function watch(c, id) {
  let [last, seen, steps, misses] = ['', 0, [], 0];
  const out = (obj, human) => {
    if (c.flags.json) c.io.out(JSON.stringify(obj));
    else if (!c.flags.quiet) c.io.out(human);
  };
  for (;;) {
    let r;
    try {
      r = await c.call(`/api/goals/${id}/events?steps=1`);
      misses = 0;
    } catch (e) {
      // A restart of the server or a lost network does not end a watch of hours.
      misses += 1;
      if (!e.retry || misses > 20) throw e;
      await c.sleep(c.pollMs);
      continue;
    }
    const g = r.goal;
    const live = g.state === 'working' || g.state === 'round';
    for (const e of r.events.slice(seen)) out({ type: 'event', ...e }, eventText(e));
    seen = r.events.length;
    const before = new Set(steps);
    steps = r.steps || [];
    if (live) for (const s of steps) if (!before.has(s)) out({ type: 'step', text: s }, `  ${clean(s)}`);
    const now = [g.state, g.round, g.why, g.pr_url].join('|');
    if (now !== last) {
      last = now;
      const more = [g.round && `(${g.round})`, g.pr_url, g.why].filter(Boolean).map(line).join('  ');
      out({ type: 'state', goal: g }, `== ${c.paint(g.state, line(g.state))}  ${more}`.trimEnd());
    }
    const code = exitOf(g.state);
    if (code !== null) {
      if (c.flags.quiet && !c.flags.json) c.io.out(line(g.state));
      return code;
    }
    await c.sleep(live ? c.pollMs : c.pollMs * 3);
  }
}

// ── The command line ──
function helpText(name) {
  const flags = (o) => Object.entries(o).map(([k, v]) => {
    const left = `${v.short ? `-${v.short}, ` : ''}--${k}${v.type === 'string' ? ' <value>' : ''}`;
    return `  ${left.padEnd(28)}${v.help}`;
  }).join('\n');
  const cmd = COMMANDS[name];
  if (cmd) return `fxa-agent ${name}${cmd.args ? ` ${cmd.args}` : ''}\n  ${cmd.help}\n${cmd.flags ? `\nFlags:\n${flags(cmd.flags)}\n` : ''}\nGlobal flags:\n${flags(GLOBAL)}`;
  const rows = Object.entries(COMMANDS).map(([k, v]) => `  ${`${k}${v.args ? ` ${v.args}` : ''}`.padEnd(30)}${v.help}`);
  return [
    'fxa-agent: give a goal to an agent, as an admin of its team', '', 'Commands:', ...rows, '', 'Global flags:', flags(GLOBAL), '',
    'Exit codes: 0 done, 1 error, 2 bad usage, 3 not signed in, 4 not an admin of the team,', '5 the goal needs a person, 6 the goal failed, stopped or its PR closed.',
  ].join('\n');
}

export function parse(argv) {
  const all = Object.assign({}, GLOBAL, ...Object.values(COMMANDS).map((x) => x.flags || {}));
  const options = Object.fromEntries(Object.entries(all).map(([k, { help, ...o }]) => [k, o]));
  let p;
  try {
    p = parseArgs({ args: argv, options, allowPositionals: true });
  } catch (e) {
    throw usage(e.message.split('. ')[0]);
  }
  const { values: flags, positionals: pos } = p;
  const name = [pos.slice(0, 2).join(' '), pos[0]].find((n) => Object.hasOwn(COMMANDS, n ?? ''));
  if (flags.help || flags.version || !pos.length) return { name, flags, help: true };
  if (!name) bad(`unknown command: ${pos.slice(0, 2).join(' ')}. See fxa-agent --help`);
  const args = pos.slice(name.split(' ').length);
  const cmd = COMMANDS[name];
  const wants = (cmd.args || '').split(' ').filter(Boolean);
  if (args.length < wants.filter((a) => a.startsWith('<')).length || args.length > wants.length) bad(`usage: fxa-agent ${name} ${cmd.args || ''}`.trim());
  for (const k of Object.keys(flags)) if (!Object.hasOwn(GLOBAL, k) && !Object.hasOwn(cmd.flags || {}, k)) bad(`${name} has no --${k}`);
  return { name, flags, args };
}

const terminal = {
  out: (s) => process.stdout.write(`${s}\n`),
  err: (s) => process.stderr.write(`${s}\n`),
  ask,
  get tty() {
    return Boolean(process.stdin.isTTY);
  },
  async stdin() {
    let s = '';
    process.stdin.setEncoding('utf8');
    for await (const x of process.stdin) s += x;
    return s;
  },
};
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

// The second argument is what a test replaces.
export async function main(argv, { env = process.env, io = terminal, google = GOOGLE, open, pollMs = 5000, sleep = wait } = {}) {
  const json = argv.includes('--json');
  try {
    const p = parse(argv);
    if (p.help) {
      io.out(p.flags.version ? VERSION : helpText(p.name));
      return EXIT.ok;
    }
    const saved = loadConfig(env);
    // cfg has the environment's client ID; saved is what a command writes back.
    const cfg = { ...saved, client_id: env.FXA_AGENT_CLIENT_ID || saved.client_id };
    const color = !json && !p.flags['no-color'] && !env.NO_COLOR && io === terminal && process.stdout.isTTY;
    const tone = (s) => ({ [EXIT.ok]: 32, [EXIT.person]: 33, [EXIT.failed]: 31 })[exitOf(s)] || 36;
    let client;
    const c = {
      env, io, google, open, pollMs, sleep, cfg, saved, flags: p.flags,
      store: () => tokenStore(env, cfg.client_id || 'default'),
      paint: (state, s) => (color ? `\x1b[${tone(state)}m${s}\x1b[0m` : s),
      print: (obj, human) => void io.out(json ? JSON.stringify(obj) : human),
      call: async (...a) => {
        const server = p.flags.server || env.FXA_AGENT_SERVER || saved.server;
        if (!server) bad('no server: run fxa-agent config set server <url> (your operator has it)');
        client ??= api({ server: serverUrl(server), idToken: idTokens({ cfg, store: c.store(), google }), log: p.flags.verbose ? io.err : undefined });
        return client(...a);
      },
    };
    return (await COMMANDS[p.name].run(c, p.args)) ?? EXIT.ok;
  } catch (e) {
    const code = e instanceof Fail ? e.code : EXIT.error;
    const m = clean(e instanceof Fail ? e.message : `unexpected error: ${e.message}`);
    io.err(json ? JSON.stringify({ error: m, code }) : `fxa-agent: ${m}`);
    return code;
  }
}
