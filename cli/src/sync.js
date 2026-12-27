import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { EXIT, Fail } from './config.js';
import { quote, remote, sshArgs } from './ssh.js';

const WHO = { GIT_AUTHOR_NAME: 'fxagent', GIT_AUTHOR_EMAIL: 'fxagent@example.com', GIT_COMMITTER_NAME: 'fxagent', GIT_COMMITTER_EMAIL: 'fxagent@example.com' };

export function git(cwd, args, env = process.env) {
  // No hook of the repo runs for our own push and commit.
  const r = spawnSync('git', ['-c', 'core.hooksPath=/dev/null', ...args], { cwd, env, encoding: 'utf8', maxBuffer: 1 << 26 });
  if (r.error) throw new Fail('git is not installed');
  return { status: r.status, out: r.stdout.trim(), err: r.stderr.trim() };
}
function must(r, what) {
  // The proxy's own error says more than what git and ssh print after it.
  const own = r.err.split('\n').find((l) => l.startsWith('fxagent: '))?.slice(9);
  if (r.status !== 0) throw new Fail(`${what}: ${own || r.err.split('\n').slice(-3).join(' ') || `status ${r.status}`}`);
  return r.out;
}
export const rootOf = (cwd, env) => must(git(cwd, ['rev-parse', '--show-toplevel'], env), 'run this in a git checkout');

// The working tree as a commit on top of HEAD, made in a copy of the index: the person's index and branch do not change.
// git skips what the repo ignores, such as .env.
export function snapshot(root, env) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'fxagent-'));
  try {
    const e = { ...env, ...WHO, GIT_INDEX_FILE: path.join(tmp, 'index') };
    const index = path.resolve(root, must(git(root, ['rev-parse', '--git-path', 'index'], env), 'cannot find the index'));
    if (fs.existsSync(index)) fs.copyFileSync(index, e.GIT_INDEX_FILE);
    const head = must(git(root, ['rev-parse', '--verify', 'HEAD^{commit}'], env), 'the checkout has no commit yet');
    must(git(root, ['add', '-A'], e), 'cannot read the working tree');
    const tree = must(git(root, ['write-tree'], e), 'cannot save the working tree');
    return must(git(root, ['commit-tree', tree, '-p', head, '-m', 'fxagent sync'], e), 'cannot save the working tree');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

const url = (key, dir) => `${key}:${dir}`;
const sshEnv = (env, key) => ({ ...env, GIT_SSH_COMMAND: ['ssh', ...sshArgs(env, key)].map(quote).join(' '), GIT_SSH_VARIANT: 'ssh' });

// The same snapshot, on the sandbox. refs/fxagent/base is the last sync, out the last pull.
const SNAP = `set -e
export GIT_AUTHOR_NAME=fxagent GIT_AUTHOR_EMAIL=fxagent@example.com GIT_COMMITTER_NAME=fxagent GIT_COMMITTER_EMAIL=fxagent@example.com
git() { command git -c core.hooksPath=/dev/null "$@"; }
ref() { git rev-parse -q --verify "refs/fxagent/$1$2" || true; }
idx=$(mktemp); trap 'rm -f "$idx"' EXIT
cp "$(git rev-parse --git-path index)" "$idx"
GIT_INDEX_FILE="$idx" git add -A
tree=$(GIT_INDEX_FILE="$idx" git write-tree)
`;

// Make the sandbox's tree equal to the local one. Edits on the sandbox that no pull has fetched stop it, unless force.
export function sync({ env, cwd, key, dir = '/workspace', force = false }) {
  const root = rootOf(cwd, env);
  const commit = snapshot(root, env);
  must(git(root, ['push', '-q', '--force', '--no-verify', url(key, dir), `${commit}:refs/fxagent/in`], sshEnv(env, key)), 'could not send the code');
  const r = remote(env, key, `cd ${quote(dir)}
${SNAP}
base=$(ref base '^{tree}'); out=$(ref out '^{tree}')
if [ -n "$base" ] && [ "$tree" != "$base" ] && [ "$tree" != "$out" ]; then
  [ ${force ? 1 : 0} = 1 ] || exit 9
  git update-ref refs/fxagent/replaced "$(git commit-tree "$tree" -p refs/fxagent/base -m 'replaced by a sync')"
fi
git add -A
git reset -q --hard ${commit}
git reset -q ${commit}^
git update-ref refs/fxagent/base ${commit}`);
  if (r.status === 9) throw new Fail('the sandbox has edits that you do not have. Get them with fxagent pull, or replace them with fxagent sync --force');
  must(r, 'the sandbox could not use the code');
  const added = must(git(root, ['ls-files', '-o', '--exclude-standard'], env), 'cannot list new files');
  return { commit, new_files: added ? added.split('\n') : [] };
}

// True when the sandbox has edits that no pull has fetched. The commit it started at counts as the first sync.
export function dirty({ env, key, dir = '/workspace' }) {
  const r = remote(env, key, `cd ${quote(dir)}
${SNAP}
base=$(ref base '^{tree}'); [ "$tree" = "\${base:-$(git rev-parse 'HEAD^{tree}')}" ] || [ "$tree" = "$(ref out '^{tree}')" ] || exit 9`);
  if (r.status === 9) return true;
  must(r, 'could not read the sandbox');
  return false;
}

// The sandbox's edits since the last sync, as the local branch fxagent/<sandbox>. Its first parent is that sync.
export function pull({ env, cwd, key, dir = '/workspace' }) {
  const root = rootOf(cwd, env);
  const r = remote(env, key, `cd ${quote(dir)}
${SNAP}
base=$(ref base); [ -n "$base" ] || exit 8
[ "$tree" != "$(ref base '^{tree}')" ] || exit 7
out=$(ref out)
if [ -z "$out" ] || [ "$tree" != "$(ref out '^{tree}')" ] || [ "$(git rev-parse "$out^1")" != "$base" ]; then
  out=$(git commit-tree "$tree" -p "$base" \${out:+-p "$out"} -m 'Edits from the sandbox')
  git update-ref refs/fxagent/out "$out"
fi
echo "$out"`);
  if (r.status === 8) throw new Fail('nothing was sent to this sandbox yet: run fxagent sync');
  if (r.status === 7) return { branch: null, stat: '' };
  must(r, 'could not read the sandbox');
  const branch = `fxagent/${key}`;
  const f = git(root, ['-c', 'fetch.fsckObjects=true', 'fetch', '-q', '--no-tags', '--no-recurse-submodules', url(key, dir), `refs/fxagent/out:refs/heads/${branch}`], sshEnv(env, key));
  if (f.status !== 0) {
    if (/non-fast-forward|refusing to fetch/.test(f.err)) throw new Fail(`the branch ${branch} is checked out, or has commits of yours. Rename it, then run fxagent pull again`, EXIT.error);
    must(f, 'could not get the edits');
  }
  return { branch, stat: must(git(root, ['diff', '--stat', `${branch}^1`, branch], env), 'cannot show the edits') };
}
