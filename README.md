<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/fxagent-dark.png">
  <img src="docs/brand/fxagent.png" alt="FxAgent" width="320">
</picture>

# FxAgent

FxAgent is an AI engineer teammate. A person asks for work in Slack, or labels a Jira ticket. An agent
does the work in a sandbox VM (a runner): it reads the code, changes it, and runs the team's stack and
tests. The result is a draft pull request, a diff or an answer. A person reviews and merges it.

This repo, [mozilla/fxagent-ctl](https://github.com/mozilla/fxagent-ctl), is the controller. Clone it into a folder named
`fxa-sandbox-ctl`, the name of its command: the scripts and the bot expect that name. It boots runners, loads teams, runs the Jira pipeline,
and pushes branches and opens PRs. It also holds the dashboard, the LLM proxy, the MCP gateway and the
infrastructure scripts. The Slack bot is in [fxa-agent-bot](https://github.com/vbudhram/fxa-agent-bot),
which calls this CLI.

## Documentation

| Read this | For |
|---|---|
| [PRODUCT.md](PRODUCT.md) | Goals, roles, principles, and each key of a team record |
| [docs/architecture.md](docs/architecture.md) | Components, trust boundaries, state, and where each thing is in the tree |
| [docs/flows.md](docs/flows.md) | A session, a pipeline pass, a runner boot, a deploy and team onboarding, with diagrams |
| [docs/glossary.md](docs/glossary.md) | The project's terms |
| [docs/mcp-gateway.md](docs/mcp-gateway.md) | The gateway's rules and its setup |
| [AI_FIXME_PIPELINE.md](AI_FIXME_PIPELINE.md) | The Jira pipeline in detail |
| [VM_AGENT_GUIDE.md](VM_AGENT_GUIDE.md) | What the agent in a runner is told |
| [skills/fxa-manager/SKILL.md](skills/fxa-manager/SKILL.md) | How to operate the manager VM |
| [skills/fxa-ctl-dev/SKILL.md](skills/fxa-ctl-dev/SKILL.md) | How to change, test and ship this repo and the bot |

[docs/README.md](docs/README.md) is the full index, with a list of the docs that are out of date.

## Three ways to give it work

- **Slack.** Tag `@FxAgent` in a thread. A question gets a quick, read-only answer. Other work starts a
  session: one runner and one conversation, which you steer with replies. After the PR opens, the thread
  follows its CI and reviews.
- **Jira.** Add the `ai-fixme` label to a ticket in a team's project. A timed pass admits the ticket,
  launches a run, opens a draft PR and handles review feedback.
- **Routines.** A team admin schedules a prompt in the dashboard, such as a code, security, performance
  or UX review. The result is a report or a PR.

## Teams

Each team is a **team record**: a validated JSON object in the state bucket, never sourced as code. It
sets the team's repos, stack, tools, access, budget, prompts and Jira project. FxA loads from its record
like every other team.

Code that a team needs is in this repo, under `profiles/<team>/`: a boot script, an image, or skills. For
example, Merino has its own runner image, and Android runs use an emulator. Support for Firefox iOS is
in test: the agent stays on a Linux runner and drives a Namespace macOS VM that has Xcode and the
simulator.

Team admins create, test and edit a team in the dashboard. A new team, and a later change to a platform
key such as the repos or egress hosts, waits for a platform admin's approval. The CLI has the same
steps:

```bash
fxa-sandbox-ctl profile create team.json     # a new team starts as a draft
fxa-sandbox-ctl profile test <team>          # boots one runner as the team
fxa-sandbox-ctl profile enable <team>        # only after the test passes
fxa-sandbox-ctl profile set <team> team.json
```

A save that would stop one of the team's saved routines is refused, with the reason. On the CLI,
`profile set ... --force` saves it anyway.

The record's `access` settings decide who can start and see a team's sessions. Repo visibility does not.
For the steps in full, see [Team onboarding](docs/flows.md#6-team-onboarding).

### Secret ticket teams

A secret ticket has a Jira security level, or a `security`, `hackerone` or `PIPE_SECRET_LABELS` label.
It never runs against a public repo. A team with `jira.secret: true` takes the secret tickets of its
project and runs them against its private work repos. For FxA, that team is `fxa-private`:

1. A platform admin creates the record with the work repo `mozilla/fxa-private` (the GitHub App installed
   on it), `stack: {kind: fxa, repo: mozilla/fxa-private}`,
   `jira: {project: FXA, queue: true, secret: true}` and `access.users`. Validation refuses a work repo
   that GitHub does not confirm as private, an open team, and Jira prefixes.
2. Run `profile test fxa-private`, then `profile enable fxa-private`.
3. Engineers add `ai-fixme` to a secret ticket, as to any ticket. Its states are
   `ai-fixme-private-<state>`, and FxA's own pass never reads it.

If a ticket has only a security level, add the `security` label too. The pipeline sees a security level
only when its Jira login can. If a secret ticket stays on `ai-fixme` for more than one pass, no active
secret team takes it, or GitHub does not confirm its repo as private: ask a platform admin.

To run one by hand: `fxa-sandbox-ctl --pipeline fxa-private jira FXA-123`.

`jira.secret` only routes tickets. The dashboard does not hide the team: its sessions, runs and snapshot show as
any team's do. A ticket that the pass marks secured, and a narrowed session, stay with team admins.

## Where it runs

The product runs on one GCE VM, the **manager**: the controller, the bot, the dashboard, the LLM proxy,
the MCP gateway and the pipeline timers. Runners are separate VMs:

| Backend | Use |
|---|---|
| `gce` | One instance for each run, deleted at the end. Slack sessions need this backend. |
| Firecracker | A faster start for Slack sessions with the FxA stack, from a snapshot on one host. It is part of `gce`, and falls back to a GCE instance. |
| `tart` | A local VM on an Apple Silicon Mac. It is the CLI's default, for `run` and `jira` only. |

Select one with `--backend gce` before the command, or with `FXA_VM_BACKEND` in `.env`.

### Set up a GCE project

```bash
cp .env.example .env                                   # then set FXA_GCE_PROJECT
gcloud auth login && gcloud auth application-default login
FXA_GCE_PROJECT=<project-id> bash infra/gce/setup.sh   # network, NAT, ssh over IAP, service account
fxa-sandbox-ctl --backend gce image build              # about 30 minutes; needs Packer
bash infra/gce/manager.sh <project-id> <zone>          # provision the manager VM
```

Set `FXA_GCE_SERVICE_ACCOUNT` in `.env` to the account that `setup.sh` creates. The secrets come from
Secret Manager: see [Secrets refresh](docs/flows.md#5-secrets-refresh).

Each pipeline runner has a maximum life (`FXA_GCE_MAX_RUN_SECONDS`, 90 minutes by default, or the team's
`caps.run_minutes`). Google deletes it at that age. Until then, a leaked runner costs money: `list` shows
it, and `stop <name>` deletes it.

## Use the CLI

`fxa-sandbox-ctl help` lists the commands. Put the global flags `--pipeline <team>` and
`--backend tart|gce` before the command.

```bash
fxa-sandbox-ctl jira FXA-1234 --dry-run      # print the prompt and the worktree path
fxa-sandbox-ctl jira FXA-1234                # run the ticket, then push the branch
fxa-sandbox-ctl finish --create-pr           # continue after Ctrl-C: push and open the PR
fxa-sandbox-ctl run <dir> -n fix -p "<task>" # an agent on a directory you choose
fxa-sandbox-ctl list                         # every agent
fxa-sandbox-ctl attach fix                   # the live terminal; Ctrl-a d to detach
fxa-sandbox-ctl stop fix                     # stop the agent and delete its VM
fxa-sandbox-ctl status                       # host resources and worktree slots
fxa-sandbox-ctl errors                       # open errors from the controller and the bot
```

`jira` pushes the branch and prints the `gh pr create` command. Add `--create-pr` to open the PR.

A run needs the LLM proxy (`FXA_LLM_PROXY_URL`). The controller writes a token for each run into the
proxy's state folder, so both must run on the same host or share that folder. With no proxy set, no
runner starts. `CLAUDE_CODE_OAUTH_TOKEN` has no effect on runners.

### A Mac for Firefox iOS work

`ios-devbox` starts a Namespace Mac with Xcode and a simulator that you drive yourself, with no agent. It
needs `nsc`, a GCP login that Namespace trusts, and `FXA_NS_WORKSPACE`.

```bash
fxa-sandbox-ctl ios-devbox up --minutes 60 --stack   # --stack: the Mac reaches your local FxA stack
fxa-sandbox-ctl ios-devbox status
fxa-sandbox-ctl ios-devbox down
```

### Settings

The CLI loads `.env` from its own folder. A variable that is already set in the shell wins.
[.env.example](.env.example) lists the common settings, and [lib/config.sh](lib/config.sh) has the GCE
defaults. Settings that are not in those files:

| Variable | Purpose |
|---|---|
| `FXA_LLM_PROXY_URL` | The LLM proxy, for example `http://10.0.0.2:8788`. `infra/gce/manager.sh` sets it on the manager. |
| `FXA_REPO` | The FxA checkout (default `~/Desktop/working2/fxa`). |
| `FXA_SECRETS_SOURCE` | The checkout that dev secrets are copied from (default: `FXA_REPO`; for a private fork of FxA, the FxA host clone). |
| `FXA_AGENT_MODEL` | The model for Claude runs (default `claude-opus-5-6`). |
| `FXA_JIRA_DRAFTS` | `1` lets a Slack session file Jira tickets from its drafts. Off by default. |
| `FXA_DIRTY_IGNORE` | An extended regex of `git status` lines to ignore when a worktree must be clean. |
| `FXA_CORE_IMAGE_TEAMS` | Teams, separated by commas, whose image builds on the core image, which has no FxA stack. |

### MCP gateway

Runners get read-only tools, such as Jira, GitHub, CI and Sentry, only through the gateway. For its
rules and setup, see [docs/mcp-gateway.md](docs/mcp-gateway.md).

## Dashboard

The dashboard shows what needs a person, what runs now and what it costs. It also has the pipeline, the
sandboxes, the sessions, the stats and the errors. Team admins manage their teams and routines there.

```bash
fxa-sandbox-ctl dashboard        # http://localhost:8787
```

On the manager, people reach it through a Cloud Run gateway behind IAP. A local dashboard listens on
`127.0.0.1` and has no login, so do not expose it. The app is in `dashboard-v2/`. Commit its built
`dist/` with each change, because the manager does not build it.

## Security model

The runner is the boundary. [Trust boundaries](docs/architecture.md#trust-boundaries) has the details and
the code paths.

- **No standing credentials.** A runner holds a token for the LLM proxy and one for the MCP gateway, each
  with a cap and an expiry. The API key, the GitHub App key and the Jira and Slack logins stay on the
  manager. The exception is a runtime secret that a team's record names for its own stack.
- **Limited egress.** The agent reaches only an allowlist of hosts, plus the hosts its team adds. It
  cannot reach private networks (except the proxy and the gateway) or the metadata server. The agent does
  not start when the firewall fails.
- **The host ships.** The controller commits, pushes and opens the PR with the GitHub App. It refuses
  changes to CI, yarn and npm config unless a team admin allowed them, and text that looks like personal
  data or a secret. The personal data check uses patterns, so it can miss an unusual form.
- **A person decides.** The agent never merges or approves a PR. Text from Jira, PRs and CI logs is data,
  not instructions.

This repo is public. Never commit a secret, an internal URL or a person's email.

## Develop

```bash
bash skills/fxa-ctl-dev/test.sh changed   # the checks for what you changed
bash skills/fxa-ctl-dev/test.sh           # all checks, on macOS and then on Ubuntu in Docker
```

The code must run on macOS (bash 3.2) and Ubuntu (bash 5). Read
[skills/fxa-ctl-dev/SKILL.md](skills/fxa-ctl-dev/SKILL.md) before you change it.

## Troubleshooting

| Problem | What to do |
|---|---|
| The boot fails at the credential step | Check that `FXA_LLM_PROXY_URL` is set and that the proxy runs. |
| A ticket does not move | Run `progress <KEY>`, then `why <KEY>`. Check `paused` too. |
| A Slack session failed | Run `session report <key or Slack link>`, then read [fxa-session-debug](skills/fxa-session-debug/SKILL.md). |
| A VM does not boot | Read `logs/<name>-vm.log`. |
| A worktree has "uncommitted changes" | Commit them, or set `FXA_DIRTY_IGNORE` for your own scratch files. |
| An agent's VM is gone but `list` still shows it | Run `reap`. |
