import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

// An error with the exit code it ends the CLI with.
export class Fail extends Error {
  constructor(message, code = 1) {
    super(message);
    this.code = code;
  }
}
export const EXIT = { ok: 0, error: 1, usage: 2, signin: 3, admin: 4, person: 5, failed: 6 };
export const KEYS = ['server', 'team', 'editor', 'client_id', 'client_secret'];
export const TEAM = /^[a-z][a-z0-9-]{1,30}$/;

const dir = (env) => path.join(env.XDG_CONFIG_HOME || path.join(env.HOME || os.homedir(), '.config'), 'fxa-agent');

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (e) {
    if (e.code === 'ENOENT') return {};
    throw new Fail(`cannot read ${file}: ${e.message}`);
  }
}

// A new file then a rename, so the file is never half written, and never readable by others.
function writeJson(file, obj) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const tmp = `${file}.${process.pid}`;
  fs.writeFileSync(tmp, `${JSON.stringify(obj, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmp, file);
}

export const loadConfig = (env) => readJson(path.join(dir(env), 'config.json'));
export const saveConfig = (env, cfg) => writeJson(path.join(dir(env), 'config.json'), cfg);

// The server's origin. The ID token goes there, so it is https, or this machine.
export function serverUrl(value) {
  let u;
  try {
    u = new URL(value);
  } catch {
    throw new Fail('the server must be a URL, such as https://dashboard.example.com', EXIT.usage);
  }
  const local = ['localhost', '127.0.0.1', '[::1]'].includes(u.hostname);
  if (u.protocol !== 'https:' && !(u.protocol === 'http:' && local)) throw new Fail('the server must be an https URL', EXIT.usage);
  if (u.username || u.password) throw new Fail('the server URL must not hold a name or a password', EXIT.usage);
  return u.origin;
}

// The refresh token: the macOS Keychain or libsecret, else a 0600 file. FXA_AGENT_TOKEN_STORE=file always uses the file.
export function tokenStore(env, account, platform = process.platform) {
  const file = path.join(dir(env), 'credentials.json');
  const run = (cmd, args, input) => spawnSync(cmd, args, { input, encoding: 'utf8', env, timeout: 30_000 });
  const only = env.FXA_AGENT_TOKEN_STORE === 'file';
  const os_ = only ? null : platform === 'darwin' ? 'mac' : platform === 'linux' ? 'linux' : null;
  const keychain = {
    mac: {
      get: () => run('security', ['find-generic-password', '-s', 'fxa-agent', '-a', account, '-w']),
      // On stdin, not in the arguments: every user of this machine can read a process's arguments.
      set: (t) => run('security', ['-i'], `add-generic-password -U -s fxa-agent -a "${account}" -w "${t}"\n`),
      del: () => run('security', ['delete-generic-password', '-s', 'fxa-agent', '-a', account]),
    },
    linux: {
      get: () => run('secret-tool', ['lookup', 'service', 'fxa-agent', 'account', account]),
      set: (t) => run('secret-tool', ['store', '--label=fxa-agent', 'service', 'fxa-agent', 'account', account], t),
      del: () => run('secret-tool', ['clear', 'service', 'fxa-agent', 'account', account]),
    },
  }[os_];
  const fromKeychain = () => {
    const r = keychain?.get();
    return r?.status === 0 ? r.stdout.trim() : '';
  };
  return {
    get: () => fromKeychain() || readJson(file)[account] || null,
    // Answers where the token is now. security -i can exit 0 on an error, so the token is read back.
    set(token) {
      const plain = /^[\w./~+=-]+$/.test(token) && /^[\w./:@ -]+$/.test(account);
      if (keychain && plain && keychain.set(token).status === 0 && fromKeychain() === token) {
        this.dropFile();
        return 'keychain';
      }
      writeJson(file, { ...readJson(file), [account]: token });
      return file;
    },
    dropFile() {
      const all = readJson(file);
      if (!(account in all)) return;
      delete all[account];
      if (Object.keys(all).length) writeJson(file, all);
      else fs.rmSync(file, { force: true });
    },
    remove() {
      keychain?.del();
      this.dropFile();
    },
  };
}
