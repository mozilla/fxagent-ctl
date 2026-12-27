import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { dir, Fail } from './config.js';

const BIN = fileURLToPath(new URL('../bin/fxagent.js', import.meta.url));
export const quote = (s) => `'${String(s).replaceAll("'", "'\\''")}'`;

// The ssh command line for a sandbox. Its key and its host key are its own, so nothing touches ~/.ssh.
export function sshArgs(env, key, bin = env.FXAGENT_BIN || BIN) {
  const home = path.join(dir(env), 'sandboxes', key);
  const id = path.join(home, 'id_ed25519');
  if (!fs.existsSync(id)) throw new Fail(`this machine has no key for ${key}: only the machine that started a sandbox can use it`);
  // ssh reads % in both options as its own tokens.
  const opt = (s) => s.replaceAll('%', '%%');
  return ['-F', '/dev/null', '-i', id, '-l', env.FXAGENT_SSH_USER || 'agent',
    ...['IdentitiesOnly=yes', 'IdentityAgent=none', 'BatchMode=yes', 'ForwardAgent=no', 'LogLevel=ERROR', 'ServerAliveInterval=20', 'ServerAliveCountMax=3',
      'StrictHostKeyChecking=accept-new', `UserKnownHostsFile="${opt(path.join(home, 'known_hosts'))}"`,
      `ProxyCommand=${opt(`${quote(process.execPath)} ${quote(bin)} proxy ${key}`)}`].flatMap((o) => ['-o', o])];
}

// Run a script on the sandbox and answer its output.
export function remote(env, key, script) {
  const r = spawnSync('ssh', [...sshArgs(env, key), key, `bash -c ${quote(script)}`], { env, encoding: 'utf8', maxBuffer: 1 << 26 });
  return { status: r.status, out: (r.stdout || '').trim(), err: (r.stderr || '').trim() };
}

// A command, or a shell with none, on this terminal. Answers its exit code.
export function interactive(env, key, command, tty) {
  const args = [...sshArgs(env, key), ...(tty ? ['-t'] : []), key, `cd ${quote(env.FXAGENT_WORKSPACE || '/workspace')} && ${command ? `bash -lc ${quote(command)}` : 'exec bash -l'}`];
  return new Promise((ok, no) => {
    const child = spawn('ssh', args, { env, stdio: 'inherit' });
    child.on('error', () => no(new Fail('ssh is not installed')));
    child.on('close', (code) => ok(code ?? 1));
  });
}
