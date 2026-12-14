# fxa-agent

Give a goal to an FxA agent from the command line. The agent does the work, opens the PR, acts on the review comments, rebases and fixes CI. You must be an admin of the team.

## Set it up

You need Node 20 or later. There is nothing to install.

1. Make the command available: `npm link` in this folder, or an alias to `cli/bin/fxa-agent.js`.
2. Ask your operator for the server's address and the OAuth client. Save them:

   ```bash
   fxa-agent config set server https://dashboard.example.com
   fxa-agent config set client_id <client id>
   fxa-agent config set client_secret    # reads stdin
   ```

3. Sign in with Google: `fxa-agent login`. On a remote shell, use `fxa-agent login --no-browser`.
4. If you are an admin of two or more teams, save the usual one: `fxa-agent team use <name>`.

The refresh token is in the macOS Keychain or in libsecret. With neither, it is in a file that only you can read. `fxa-agent logout` revokes it.

## Use it

```bash
fxa-agent goal start "Fix the flaky signin test" --dry-run   # check it, start nothing
fxa-agent goal start -f goal.md --jira ABC-123 --reviewer octocat --watch
fxa-agent goal list --mine
fxa-agent goal show g-12
fxa-agent goal reply g-12 "Use the second option"
fxa-agent goal round g-12 --rebase
fxa-agent goal stop g-12
```

`fxa-agent --help` lists each command. `fxa-agent goal start --help` lists the flags of a goal.

A goal follows its PR until the PR merges or closes, 14 days at most. `--until pr` ends it when the PR opens, and `--until green` when CI passes. When the automatic rounds are used, the goal is `needs-you`: a reply or a round starts it again. The agent never merges and never approves.

In a script, use `--json` and the exit code: 0 done, 1 error, 2 bad usage, 3 not signed in, 4 not an admin of the team, 5 the goal needs a person, 6 the goal failed, stopped or its PR closed.

## Test it

`npm test` runs the CLI against a fake server. `bash lib/cli.check.sh` also runs it against the real dashboard server and controller, offline.
