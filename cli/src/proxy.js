import { EXIT, Fail } from './config.js';

const HIGH = 1 << 20; // stop reading stdin while this much waits to be sent

// ssh's ProxyCommand: stdin and stdout, over a WebSocket through the gateway, to the sandbox's sshd.
export async function proxy({ server, idToken, key, input = process.stdin, output = process.stdout }) {
  const url = `${server}/d/${key}/ssh`;
  const headers = { Authorization: `Bearer ${await idToken()}` };
  const ws = new WebSocket(url.replace(/^http/, 'ws'), { headers });
  ws.binaryType = 'arraybuffer';
  const closed = new Promise((ok) => ws.addEventListener('close', (e) => ok(e), { once: true }));
  const opened = await new Promise((ok) => {
    ws.addEventListener('open', () => ok(true), { once: true });
    ws.addEventListener('error', () => ok(false), { once: true });
  });
  if (!opened) throw await refusal(url, headers);
  ws.addEventListener('message', (e) => output.write(Buffer.from(e.data)));
  ws.addEventListener('error', () => {}); // close follows, and ends the wait
  (async () => {
    for await (const chunk of input) {
      if (ws.readyState !== WebSocket.OPEN) return;
      ws.send(chunk);
      while (ws.bufferedAmount > HIGH && ws.readyState === WebSocket.OPEN) await new Promise((r) => setTimeout(r, 5));
    }
    ws.close();
  })().catch(() => ws.close());
  const { code, reason } = await closed;
  input.destroy?.();
  if (code === 1011) throw new Fail(reason || 'the sandbox did not answer');
  return EXIT.ok;
}

// A WebSocket error has no status, so a plain request to the same address asks why.
async function refusal(url, headers) {
  const status = await fetch(url, { headers, redirect: 'manual', signal: AbortSignal.timeout(30_000) }).then((r) => r.status, () => 0);
  if (status === 401 || (status >= 300 && status < 400)) return new Fail('the server does not accept your sign-in. Run fxagent login', EXIT.signin);
  if (status === 403) return new Fail('your account cannot use this sandbox', EXIT.admin);
  if (status === 404) return new Fail('sandbox not found: it may have ended');
  return new Fail(`the gateway did not open the connection${status ? ` (status ${status})` : ''}; try again`);
}
