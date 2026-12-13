---
name: team-verify
description: Verify a change in this team's sandbox with the commands that the team set up. Runs the team's quality, unit and integration commands, then starts the team's services and its app and checks the health URL. Use it after each change, before you say the work is done.
---

# Verify a change

```bash
bash ~/.claude/skills/team-verify/verify.sh           # each verify command, then the services, the app and its health URL
bash ~/.claude/skills/team-verify/verify.sh --quick   # only the quality and unit commands
bash ~/.claude/skills/team-verify/verify.sh --live    # only the services, the app and its health URL
```

The team's admins set the commands in the team record (`setup`). The runner holds them in
`/etc/fxa-team-setup/`, one file for each: `install`, `up`, `down`, `run`, `health`, `quality`, `unit`,
`integration`. A file that is not there means the team set no such command, and its row is left out.

- Exit 0 means every row passed. Report the verdict table, not the whole log.
- Each row names its log file. Read the log when a row fails.
- The run writes `.fxa-verify-verdict.txt` in the checkout. The host reads it for the PR. Do not edit it.
- The `--live` step leaves the services and the app up, so you can call the app yourself. Its log is `/home/agent/.team-app.log`.
- The network is an allowlist. A command that needs another host fails until a platform admin approves the host for the team.
