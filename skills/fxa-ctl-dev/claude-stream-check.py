#!/usr/bin/env python3
"""Check the stream-json protocol that the controller relies on against a real claude binary.

    python3 skills/fxa-ctl-dev/claude-stream-check.py <path to claude>

Run it before each Claude Code pin bump. It needs a Claude login or ANTHROPIC_API_KEY and spends
a few cents (haiku, short prompts). It is not part of test.sh. The controller's own checks use
lib/testdata/fake-claude-stream.sh: each case here proves that the real binary behaves as the fake does.
Env: FXA_STREAM_CHECK_MODEL (default claude-haiku-4-5).
"""
import json, os, shutil, signal, subprocess, sys, tempfile, threading, time, uuid

MODEL = os.environ.get('FXA_STREAM_CHECK_MODEL', 'claude-haiku-4-5')
CASE_TIMEOUT = 240
PROCS, TMP = [], []


class Fail(Exception):
    pass


def check(cond, msg):
    if not cond:
        raise Fail(msg)


def child_env(drop_key=False):
    e = dict(os.environ, ENABLE_CLAUDEAI_MCP_SERVERS='false')
    # The real binary refuses to start inside another Claude Code session without this.
    for k in list(e):
        if k == 'CLAUDECODE' or (k.startswith('CLAUDE_CODE_') and 'TOKEN' not in k):
            e.pop(k)
    if drop_key:
        e.pop('ANTHROPIC_API_KEY', None)
    return e


def user_line(text, u):
    return json.dumps({"type": "user", "uuid": u, "message": {"role": "user", "content": text}}) + "\n"


def interrupt_line():
    return json.dumps({"type": "control_request", "request_id": uuid.uuid4().hex[:8], "request": {"subtype": "interrupt"}}) + "\n"


def is_result(o): return o.get('type') == 'result'
def is_tool_use(o): return o.get('type') == 'assistant' and 'tool_use' in json.dumps(o)


class Proc:
    """One open claude process. It reads a pipe from `tail -f` of an append-only file, as on a runner."""

    def __init__(self, tools='Bash', settings=None, drop_key=False):
        self.dir = tempfile.mkdtemp(dir=TMP[0])
        self.inp = os.path.join(self.dir, 'in.jsonl')
        open(self.inp, 'w').close()
        self.feed = subprocess.Popen(['tail', '-n', '+1', '-f', self.inp], stdout=subprocess.PIPE)
        self.p = None
        PROCS.append(self)
        # Production differs in three ways, all on purpose: the full tool list (these cases need only Bash),
        # no isolation flags (they keep the user's hooks, MCP servers and settings out of the check),
        # and the apiKeyHelper only in its own case (a login-only machine has no key to point it at).
        cmd = [CLAUDE, '-p', '--model', MODEL, '--input-format', 'stream-json', '--output-format', 'stream-json',
               '--verbose', '--replay-user-messages', '--include-partial-messages', '--setting-sources', 'project',
               '--strict-mcp-config', '--tools', tools, '--permission-mode', 'bypassPermissions']
        if settings:
            cmd += ['--settings', settings]
        self.p = subprocess.Popen(cmd, cwd=self.dir, env=child_env(drop_key), stdin=self.feed.stdout,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.feed.stdout.close()
        self.ev, self.cv = [], threading.Condition()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        for line in self.p.stdout:
            try:
                o = json.loads(line)
            except ValueError:
                o = {'type': 'raw', 'line': line.rstrip()[:200]}
            with self.cv:
                self.ev.append((time.time(), o))
                self.cv.notify_all()

    def send(self, line):
        with open(self.inp, 'a') as f:
            f.write(line)
        return time.time(), len(self.ev)

    def wait(self, pred, start, to=90):
        end, i = time.time() + to, start
        with self.cv:
            while True:
                while i < len(self.ev):
                    if pred(self.ev[i][1]):
                        return i
                    i += 1
                # The process is gone and its output is read: nothing more will come.
                if time.time() > end or not self.reader.is_alive():
                    return None
                self.cv.wait(0.2)

    def last_line(self):
        raw = [o.get('line') for _, o in self.ev if o.get('type') == 'raw']
        return raw[-1] if raw else None

    def turn(self, text, to=90):
        """Send one user message. Return (uuid, start index, result event, seconds)."""
        u = str(uuid.uuid4())
        t, s = self.send(user_line(text, u))
        i = self.wait(is_result, s, to)
        check(i is not None, 'no result for %r (process %s, last raw output: %s)' % (
            text[:40], 'alive' if self.alive() else 'exited %s' % self.p.poll(), self.last_line()))
        return u, s, self.ev[i][1], self.ev[i][0] - t

    def alive(self):
        return self.p.poll() is None

    def stop(self):
        for pr, group in ((self.p, True), (self.feed, False)):
            if pr is None:
                continue
            try:
                os.killpg(pr.pid, signal.SIGKILL) if group else pr.kill()
            except OSError:
                pass
            try:
                pr.wait(5)
            except Exception:
                pass

    def cost(self):
        c = [o.get('total_cost_usd') or 0 for _, o in getattr(self, 'ev', []) if is_result(o)]
        return max(c) if c else 0


def uuids(res):
    return res.get('user_message_uuids')


def sleep_cmd(n):
    return "Run this bash command in the foreground with a 120000 ms timeout: python3 -c 'import time; time.sleep(%d)'. Then reply done." % n


# ---- cases on one shared process -------------------------------------------------------------

def c_two_turns(S):
    p = S['main'] = Proc()
    pid = p.p.pid
    S['t1'] = p.turn('Reply only one.')
    S['t2'] = p.turn('Reply only two.')
    for _, _, r, _ in (S['t1'], S['t2']):
        check(r.get('subtype') == 'success' and r.get('is_error') is False and (r.get('result') or '').strip(), 'bad result %s' % r.get('subtype'))
    check(p.alive() and p.p.pid == pid, 'the process did not stay up')
    return 'second turn %.1fs' % S['t2'][3]


def c_uuid_echo(S):
    p = S['main']
    for u, s, r, _ in (S['t1'], S['t2']):
        echoes = [o for _, o in p.ev[s:] if o.get('type') == 'user' and o.get('uuid') == u]
        check(echoes and echoes[0].get('isReplay') is True, 'no user echo with isReplay true for the sent uuid')


def c_result_uuids(S):
    for u, s, r, _ in (S['t1'], S['t2']):
        check(uuids(r) == [u], 'user_message_uuids is %r, want [%s]' % (uuids(r), u))


def c_init_per_turn(S):
    p = S['main']
    for _, s, r, _ in (S['t1'], S['t2']):
        end = p.wait(lambda o: o is r, s, 1)
        n = sum(1 for _, o in p.ev[s:end] if o.get('type') == 'system' and o.get('subtype') == 'init')
        check(n == 1, '%d system/init events in one turn, want 1' % n)
    sids = set(o['session_id'] for _, o in p.ev if o.get('session_id'))
    check(len(sids) == 1, '%d session ids on one process' % len(sids))


def c_partial_messages(S):
    p = S['main']
    u = str(uuid.uuid4()); _, s = p.send(user_line('Write five sentences about the sea.', u))
    i = p.wait(is_result, s, 90); check(i is not None, 'no result')
    n = sum(1 for _, o in p.ev[s:i] if o.get('type') == 'stream_event')
    check(n > 0, 'no stream_event line between the send and the result, with --include-partial-messages')
    check(uuids(p.ev[i][1]) == [u], 'result names %r, want [%s]' % (uuids(p.ev[i][1]), u))
    return '%d stream_event lines' % n


def c_message_during_tool(S):
    p = S['main']
    ua = str(uuid.uuid4()); _, s = p.send(user_line(sleep_cmd(12), ua))
    check(p.wait(is_tool_use, s, 40) is not None, 'the tool call never started')
    ub = str(uuid.uuid4()); p.send(user_line('Reply only: second', ub))
    i = p.wait(is_result, s, 90); check(i is not None, 'no result')
    r = p.ev[i][1]
    check(ub in (uuids(r) or []) and ua in (uuids(r) or []), 'result names %r, want both messages in one turn' % uuids(r))
    time.sleep(4)
    n = sum(1 for _, o in p.ev[s:] if is_result(o))
    check(n == 1, '%d results for the two messages, want 1' % n)


def c_interrupt(S):
    p = S['main']
    u = str(uuid.uuid4()); _, s = p.send(user_line(sleep_cmd(40), u))
    check(p.wait(is_tool_use, s, 40) is not None, 'the tool call never started')
    time.sleep(2)
    t, _ = p.send(interrupt_line())
    i = p.wait(is_result, s, 20); check(i is not None, 'no result after the interrupt')
    r, dt = p.ev[i][1], p.ev[i][0] - t
    check(dt < 5, 'result came after %.1fs, want under 5' % dt)
    # The controller drops an abort when aborted is true and the final text is empty (_session_parse, _session_open_own).
    check(r.get('subtype') == 'error_during_execution', 'subtype %r, want error_during_execution (aborted)' % r.get('subtype'))
    check(r.get('result') in ('', None), 'result text is %d chars, want 0 (an empty abort)' % len(r.get('result') or ''))
    check(u in (uuids(r) or []), 'user_message_uuids %r does not name the interrupted message' % uuids(r))
    time.sleep(2)
    check(p.alive(), 'the process exited after the interrupt')
    nu, _, nr, _ = p.turn('Reply only: next')
    check(nr.get('subtype') == 'success' and uuids(nr) == [nu], 'the next message got %r naming %r' % (nr.get('subtype'), uuids(nr)))
    return 'result after %.2fs, subtype=%s is_error=%s result_len=%d' % (dt, r.get('subtype'), r.get('is_error'), len(r.get('result') or ''))


def c_idle_interrupt(S):
    p = S['main']
    n = len(p.ev)
    p.send(interrupt_line())
    time.sleep(4)
    new = [o for _, o in p.ev[n:]]
    kinds = sorted(set(o.get('type', '?') + ('/' + o['subtype'] if o.get('subtype') else '') for o in new))
    check(p.alive(), 'the process exited on an idle interrupt')
    check(not any(is_result(o) for o in new), 'an idle interrupt wrote a result')
    u, _, r, _ = p.turn('Reply only: after')
    check(r.get('subtype') == 'success' and uuids(r) == [u], 'the next message got %r naming %r' % (r.get('subtype'), uuids(r)))
    return 'alive, no result, wrote: %s' % (', '.join(kinds) or 'nothing')


# ---- cases on the background-command process -------------------------------------------------

def c_self_started(S):
    p = S['bg'] = Proc(tools='Bash,Monitor,TaskStop')
    u, s, _, _ = p.turn('Run this bash command with run_in_background true: sleep 8; echo BGDONE. Reply only started. When it later ends, reply only: saw BGDONE.')
    n = len(p.ev)
    i = p.wait(is_result, n, 60); check(i is not None, 'no self-started turn after the background command')
    r2 = p.ev[i][1]
    check('BGDONE' in (r2.get('result') or ''), 'the second result is not the background command\'s: %r' % (r2.get('result') or '')[:60])
    ids = uuids(r2)
    check(ids in (None, []), 'self-started result names %r, want none' % ids)
    check(u not in (ids or []), 'self-started result names the earlier host uuid')
    return 'user_message_uuids %s' % ('absent' if ids is None else 'empty')


def c_eof_exit(S):
    p = S['bg']
    p.feed.kill(); t = time.time()
    try:
        rc = p.p.wait(20)
    except subprocess.TimeoutExpired:
        raise Fail('still running 20s after the input ended')
    check(rc == 0, 'exit code %s, want 0' % rc)
    return 'exit 0 in %.1fs' % (time.time() - t)


# ---- the apiKeyHelper case -------------------------------------------------------------------

def c_api_key_helper(S):
    key = os.environ.get('ANTHROPIC_API_KEY')
    if not key:
        p = S['key'] = Proc(settings=json.dumps({"apiKeyHelper": "true"}))
        _, _, r, _ = p.turn('Reply only: ok')
        check(r.get('subtype') == 'success', 'the login turn got %r with --settings' % r.get('subtype'))
        return 'ok (login, helper not exercised)'
    f = os.path.join(TMP[0], 'key')
    fd = os.open(f, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as fh:
        fh.write(key + '\n')
    p = S['key'] = Proc(settings=json.dumps({"apiKeyHelper": "cat " + f}), drop_key=True)
    _, _, r, _ = p.turn('Reply only: ok')
    os.unlink(f)
    check(r.get('subtype') == 'success' and (r.get('result') or '').strip(), 'the helper turn got %r' % r.get('subtype'))
    # A login would answer too: apiKeySource shows which credential the process used ("none" is the login).
    src = next((o.get('apiKeySource') for _, o in p.ev if o.get('subtype') == 'init'), None)
    check(src not in (None, 'none'), 'init apiKeySource is %r: the helper was not used' % src)
    return 'apiKeySource %s' % src


CASES = [
    ('two_turns', c_two_turns), ('uuid_echo', c_uuid_echo), ('result_uuids', c_result_uuids),
    ('init_per_turn', c_init_per_turn), ('partial_messages', c_partial_messages), ('message_during_tool', c_message_during_tool),
    ('interrupt', c_interrupt), ('idle_interrupt', c_idle_interrupt),
    ('self_started_turn', c_self_started), ('eof_exit', c_eof_exit), ('api_key_helper', c_api_key_helper),
]
# A case that needs the main process fails fast if the first case did not start it.
NEEDS_MAIN = {'partial_messages', 'uuid_echo', 'result_uuids', 'init_per_turn', 'message_during_tool', 'interrupt', 'idle_interrupt'}


def on_alarm(*_):
    raise Fail('case timed out after %ds' % CASE_TIMEOUT)


def cleanup():
    for p in PROCS:
        p.stop()
    for d in TMP:
        shutil.rmtree(d, ignore_errors=True)


def main():
    global CLAUDE
    if len(sys.argv) != 2 or not os.path.isfile(sys.argv[1]) or not os.access(sys.argv[1], os.X_OK):
        print('usage: claude-stream-check.py <path to claude executable>', file=sys.stderr)
        return 2
    CLAUDE = os.path.abspath(sys.argv[1])
    TMP.append(tempfile.mkdtemp(prefix='claude-stream-check-'))
    signal.signal(signal.SIGALRM, on_alarm)
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    S, failed = {}, 0
    try:
        for name, fn in CASES:
            signal.alarm(CASE_TIMEOUT)
            try:
                if name in NEEDS_MAIN and 'main' not in S:
                    raise Fail('skipped: the two_turns case did not start the process')
                note = fn(S)
                print('ok %s%s' % (name, ': ' + note if note else ''), flush=True)
            except Fail as e:
                failed += 1
                print('FAIL %s: %s' % (name, e), flush=True)
            except Exception as e:
                failed += 1
                print('FAIL %s: %s: %s' % (name, type(e).__name__, e), flush=True)
            finally:
                signal.alarm(0)
        cost = sum(p.cost() for p in PROCS)
        sev = sum(1 for p in PROCS for _, o in getattr(p, 'ev', []) if o.get('type') == 'stream_event')
        print('%d of %d cases ok, %d failed; %d stream_event lines in all; model %s, cost about $%.3f' % (len(CASES) - failed, len(CASES), failed, sev, MODEL, cost), flush=True)
    except KeyboardInterrupt:
        print('interrupted', file=sys.stderr)
        return 1
    finally:
        cleanup()
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
