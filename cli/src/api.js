import { EXIT, Fail } from './config.js';

// One call to the dashboard. body: a POST. again: the call is safe to repeat once when the network fails.
export function api({ server, idToken, log = () => {} }) {
  return async function call(path, body, { again = body === undefined } = {}) {
    const headers = { Authorization: `Bearer ${await idToken()}`, Accept: 'application/json', ...(body ? { 'Content-Type': 'application/json' } : {}) };
    let res;
    for (let left = again ? 2 : 1; !res; ) {
      try {
        // A redirect is the sign-in page of the proxy, so it is never followed with the token.
        res = await fetch(server + path, { method: body ? 'POST' : 'GET', headers, body: body && JSON.stringify(body), redirect: 'manual', signal: AbortSignal.timeout(150_000) });
      } catch (e) {
        left -= 1;
        log(`${path}: ${e.cause?.code || e.name}`);
        if (!left) throw Object.assign(new Fail(`${server} did not answer (${e.cause?.code || e.name})`), { retry: true });
      }
    }
    log(`${body ? 'POST' : 'GET'} ${path}: ${res.status}${res.headers.get('x-cloud-trace-context') ? ` request ${res.headers.get('x-cloud-trace-context')}` : ''}`);
    const text = await res.text();
    let out = null;
    try {
      out = JSON.parse(text);
    } catch {
      // the proxy's own pages are HTML
    }
    if (res.ok && out !== null) return out;
    const why = out?.error;
    if ((res.status >= 300 && res.status < 400) || res.status === 401) throw new Fail(`the server does not accept your sign-in${why ? `: ${why}` : ''}. Run fxa-agent login`, EXIT.signin);
    if (res.status === 403) throw new Fail(why || 'your account has no access to this server; ask your operator', EXIT.admin);
    if (res.ok) throw new Fail(`${server} did not answer JSON: is it the dashboard's address?`);
    throw Object.assign(new Fail(String(why || `the server answered ${res.status}`).replace(/^ERROR: /, '')), { status: res.status, retry: res.status >= 500 });
  };
}
