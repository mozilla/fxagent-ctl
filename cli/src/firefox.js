import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { Fail } from './config.js';
import { sshArgs } from './ssh.js';
import { rootOf } from './sync.js';

// FxA's services name each other by localhost:<port>, so each port keeps its number here. As in FxA's
// _scripts/pr-debug.sh, without Redis, and with the Sync server (8000).
const PORTS = '3030 9000 3000 9001 9300 1111 1112 8000 8040 8080 8091 8095 9130 9160';
const LAUNCHER = 'packages/fxa-dev-launcher/bin/fxa-dev-launcher.mjs';

// A connection, not a bind: macOS lets a bind to 127.0.0.1 pass while a server has *:port.
const listens = (port) => Promise.any(['127.0.0.1', '::1'].map((host) => new Promise((ok, no) => {
  const s = net.connect({ port, host, timeout: 1000 }, () => (s.destroy(), ok(true)));
  s.on('error', no).on('timeout', () => (s.destroy(), no(new Error('timeout'))));
}))).catch(() => false);
const answers = (url) => fetch(url, { signal: AbortSignal.timeout(5000) }).then((r) => (r.body?.cancel(), r.ok), () => false);

// Forward the stack's ports, wait for the stack, then run FxA's own Firefox launcher until the person quits it.
export async function firefox({ env, cwd, key, say, wait = 600 }) {
  const root = rootOf(cwd, env);
  if (!fs.existsSync(path.join(root, LAUNCHER))) throw new Fail('run this in an FxA checkout');
  const ports = (env.FXAGENT_PORTS || PORTS).split(' ').map((p) => p.split(':')).map(([here, there = here]) => ({ here, there }));
  const busy = (await Promise.all(ports.map(async (p) => ((await listens(+p.here)) ? p.here : '')))).filter(Boolean);
  if (busy.length) throw new Fail(`these ports are in use on this machine: ${busy.join(', ')}. Stop what uses them (a local stack: yarn stop), then try again`);

  const args = [...sshArgs(env, key), '-N', '-o', 'ExitOnForwardFailure=yes', ...ports.flatMap((p) => ['-L', `${p.here}:127.0.0.1:${p.there}`]), key];
  let done = false, tunnel, browser, failed;
  const stop = () => {
    done = true;
    tunnel?.kill();
    browser?.kill();
  };
  process.on('SIGINT', stop).on('SIGTERM', stop);
  // The gateway ends a connection after an hour, so connect again. Three quick failures in a row are an error.
  const tunnels = (async () => {
    for (let quick = 0; !done; ) {
      const at = Date.now();
      tunnel = spawn('ssh', args, { env, stdio: ['ignore', 'ignore', 'inherit'] });
      await new Promise((ok) => tunnel.on('close', ok).on('error', ok));
      if (done) return;
      quick = Date.now() - at < 30_000 ? quick + 1 : 0;
      if (quick === 3) {
        failed = new Fail('the connection to the sandbox failed');
        return stop();
      }
      await sleep(1000);
    }
  })();
  try {
    say('Waiting for the stack in the sandbox...');
    const [web, auth] = ports;
    const up = async () => (await answers(`http://localhost:${web.here}/`)) && (await answers(`http://localhost:${auth.here}/__heartbeat__`));
    for (const end = Date.now() + wait * 1000; !done && !(await up()); await sleep(1000))
      if (Date.now() > end) throw new Fail('the stack in the sandbox does not answer. Look at it with fxagent ssh, then yarn pm2 list');
    if (!done) {
      say(`The sandbox's stack is at http://localhost:${web.here}. Quit Firefox or press Ctrl-C to disconnect.`);
      browser = spawn(process.execPath, [LAUNCHER], { cwd: root, env: { ...env, FXA_ENV: 'local' }, stdio: ['ignore', 'inherit', 'inherit'] });
      const code = await new Promise((ok) => browser.on('close', ok).on('error', () => ok(1)));
      if (code && !done) throw new Fail('Firefox did not start. Run yarn install in this checkout, then try again');
    }
    if (failed) throw failed;
  } finally {
    stop();
    await tunnels;
    process.off('SIGINT', stop).off('SIGTERM', stop);
  }
}
