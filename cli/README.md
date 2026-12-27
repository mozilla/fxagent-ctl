# fxagent

A command line for developers: a sandbox for your team's repo, with your local code in it.

## Set it up

You need Node 22 or later. There is nothing to install.

1. Make the command available: `npm link` in this folder, or an alias to `cli/bin/fxagent.js`.
2. Ask your operator for the server's address and the OAuth client. Save them:

   ```bash
   fxagent config set server https://dashboard.example.com
   fxagent config set client_id <client id>
   fxagent config set client_secret    # reads stdin
   ```

3. Sign in with Google: `fxagent login`. On a remote shell, use `fxagent login --no-browser`.

The refresh token is in the macOS Keychain or in libsecret. With neither, it is in a file that only you can read. `fxagent logout` revokes it.

## Start and stop a sandbox

- `fxagent up --team <team>` starts one and waits until it is ready, which takes some minutes. Save your team with `fxagent config set team <team>`. The other commands then use this sandbox.
- `fxagent status` lists your sandboxes.
- `fxagent down` deletes the sandbox. It stops if the sandbox has edits that you do not have, and `--force` loses them.

You can have one sandbox, and a team can have two. The people in the team's record can start one. If the team has runtime secrets, only its admins can.

## When a sandbox ends

A sandbox ends in one of these ways, and there is no warning before it:

- You run `fxagent down`.
- It is idle for 30 minutes. An open connection counts as use: `ssh`, `run` or `firefox`. So does heavy work, such as a test run in the background. A background process that uses little CPU does not count. If your laptop sleeps, the connection closes and the 30 minutes start.
- It is 4 hours old. This limit applies also while you use it.
- The operator stops it.

The VM is then deleted. This is what stays and what goes:

| What | After the end |
|---|---|
| Your local checkout | It does not change |
| Edits that you got with `fxagent pull` | They stay on the local branch `fxagent/<sandbox>` |
| Edits in the sandbox that you did not pull | They are gone for you. `fxagent down` stops and tells you first, but the other ways do not |
| Installed packages, test accounts, databases, logs, running commands | They are gone |

When you or the idle rule stops a sandbox, the server first tries to save its code changes and dev database. It keeps them for about 30 days. No `fxagent` command can read this copy, so ask your operator if you lost something important. At the 4 hour limit, the VM can go before the copy is made.

### Continue your work

A sandbox cannot resume. Your checkout is the source, so start a new sandbox and send your code again:

1. `fxagent status` shows the sandboxes of the last day, and why each one ended.
2. If you pulled edits that you did not apply, apply them. `git diff --binary fxagent/<old sandbox>^1 fxagent/<old sandbox> | git apply -3` does this.
3. `fxagent up` starts a new, clean sandbox with a new name.
4. `fxagent run '<command>'` or `fxagent sync` sends your working tree. For FxA, the stack starts by itself, but you must make your test accounts again.

If only the connection closes, the sandbox still runs. Run the command again. The gateway closes each connection after 60 minutes at most.

## Work in a sandbox

Run these in your checkout. They use the last sandbox that you started. For another one, use `--sandbox`, or set `FXAGENT_SANDBOX`.

- `fxagent sync` makes the sandbox's tree the same as yours, with new files and edits that you did not commit. Files that git ignores, such as `.env`, stay on your machine. It lists the files that git does not track yet. It stops if the sandbox has edits that you do not have, and `--force` replaces them.
- `fxagent run '<command>'` syncs, then runs the command in the repo.
- `fxagent pull` puts the sandbox's edits on the local branch `fxagent/<sandbox>`. It does not change your working tree. It prints the command that applies them.
- `fxagent ssh` opens a shell.
- `fxagent firefox` is for FxA. It forwards the ports of the stack to the same ports on your machine, waits for the stack, and opens a local Firefox with FxA's own dev profile. If a local stack uses the ports, it names them and stops. Payments do not work in a sandbox.

Nothing goes to GitHub.

## Use it from a coding agent

`cli/skills/fxagent/SKILL.md` tells an agent how to use the CLI. For Claude Code, run this in the root of this repo:

```bash
mkdir -p ~/.claude/skills && ln -s "$PWD/cli/skills/fxagent" ~/.claude/skills/fxagent
```

For another agent, point its instructions, such as `AGENTS.md`, at the file.

## How the connection works

`fxagent proxy <sandbox>` is an ssh `ProxyCommand`. It opens a WebSocket to the gateway with your Google sign-in, and the gateway relays the bytes to the ssh server of the sandbox. The gateway lets in only the owner of the sandbox. The ssh server then asks for the sandbox's own key.

## Test it

`npm test` runs the CLI against a fake server. `bash lib/cli.check.sh` also runs ssh and a git push through the real gateway code to a local sshd, offline.
