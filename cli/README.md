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

You can have one sandbox, and a team can have two. A sandbox ends after 30 minutes with no connection and no work, and after 4 hours in any case. Get your edits with `fxagent pull` before that. The people in the team's record can start one. If the team has runtime secrets, only its admins can.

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
