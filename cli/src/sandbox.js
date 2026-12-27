import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { dir, Fail } from './config.js';
import { dirty } from './sync.js';

const NAME = /^agent-[a-z0-9]{4,12}$/;
const home = (env) => path.join(dir(env), 'sandboxes');
const pause = (ms) => new Promise((ok) => setTimeout(ok, ms));
const list = async (call) => (await call('/api/sandboxes')).sandboxes || [];

// Start a sandbox and wait until it answers. Its key is made here, and the private half never leaves this machine.
export async function up({ env, call, team, started, say = () => {}, sleep = pause, minutes = 20 }) {
  fs.mkdirSync(home(env), { recursive: true, mode: 0o700 });
  const tmp = fs.mkdtempSync(path.join(home(env), 'new-'));
  let name;
  try {
    const k = spawnSync('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-C', 'fxagent', '-f', path.join(tmp, 'id_ed25519')], { encoding: 'utf8' });
    if (k.status !== 0) throw new Fail('ssh-keygen did not make a key: is OpenSSH installed?');
    ({ name } = await call('/api/sandboxes', { team, key: fs.readFileSync(path.join(tmp, 'id_ed25519.pub'), 'utf8').trim() }));
    // The name becomes a path.
    if (!NAME.test(name)) throw new Fail('the server did not name the sandbox');
    fs.renameSync(tmp, path.join(home(env), name));
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  started(name);
  say(`Starting ${name} for ${team}. This takes a few minutes. If you stop waiting, fxagent status shows it.`);
  for (const end = Date.now() + minutes * 60_000; Date.now() < end; ) {
    await sleep(5000);
    let b;
    try {
      b = (await list(call)).find((x) => x.name === name);
    } catch (e) {
      if (!e.retry) throw e;
      continue;
    }
    if (b?.state === 'active') return b;
    if (b && b.state !== 'starting') throw new Fail(`${name} did not start: ${b.why || b.state}`);
  }
  throw new Fail(`${name} is not up after ${minutes} minutes. Look at fxagent status, or stop it with fxagent down --force`);
}

// here: this machine has the key.
export const status = async ({ env, call }) => (await list(call)).map((b) => ({ ...b, here: NAME.test(b.name) && fs.existsSync(path.join(home(env), b.name, 'id_ed25519')) }));

export async function down({ env, call, key, dir: at, force }) {
  const b = (await list(call)).find((x) => x.name === key);
  if (b?.state === 'active' && !force) {
    let edits;
    try {
      edits = dirty({ env, key, dir: at });
    } catch (e) {
      throw new Fail(`${e.message}. To stop it without a look at its edits: fxagent down --force`);
    }
    if (edits) throw new Fail('the sandbox has edits that you do not have. Get them with fxagent pull, or lose them with fxagent down --force');
  }
  await call(`/api/sandboxes/${key}/down`, {});
  fs.rmSync(path.join(home(env), key), { recursive: true, force: true });
}
