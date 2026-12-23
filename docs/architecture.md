# Architecture

This page gives the components, their boundaries, the trust rules and where each thing is.
[flows.md](flows.md) shows how they work together. [glossary.md](glossary.md) defines the terms.

Each claim names the file that shows it. When this page and the code disagree, the code is the fact.

## The system on one page

```mermaid
flowchart LR
  person["Person in Slack"]
  jira["Jira (label ai-fixme)"]
  github["GitHub"]
  anthropic["Anthropic API"]
  upstream["MCP upstream servers"]

  subgraph manager["Manager VM (user fxa)"]
    bot["Slack bot (fxa-agent-bot repo)"]
    ctl["Controller: fxa-sandbox-ctl + lib/"]
    timers["Pass timers: claude-job.sh"]
    proxy["LLM proxy :8788"]
    gateway["MCP gateway :8789"]
    dash["Dashboard :8787"]
    state[("State: session files, pipeline state, fxa.db, team cache")]
  end

  subgraph runners["Runners (user agent, egress firewall)"]
    gce["GCE instance, one for each run"]
    fc["Firecracker slot on the runner host"]
    answer["Answer runner (read-only)"]
  end

  bucket[("GCS state bucket: team records, mirrors, backups")]
  secrets[("Secret Manager")]
  iap["Cloud Run gateway behind IAP"]

  person --> bot
  bot -->|"runs CLI commands"| ctl
  timers -->|"precheck, then claude -p"| ctl
  ctl -->|"ssh: boot, steer, pull the tree"| runners
  ctl -->|"push, PR (GitHub App)"| github
  ctl -->|"labels, comments"| jira
  ctl --- state
  dash --- state
  runners -->|"model calls, run token"| proxy
  runners -->|"read-only tools, run token"| gateway
  proxy -->|"API key"| anthropic
  gateway -->|"upstream credentials"| upstream
  secrets -->|"fxa-secrets at boot"| manager
  ctl --- bucket
  iap --> dash
```

## Components

### Controller

- **What:** the bash CLI `fxa-sandbox-ctl`. It sources every file of `lib/` and dispatches one
  subcommand in `main` (`fxa-sandbox-ctl`). `usage` in the same file lists the commands.
- **Owns:** runner lifecycle (`lib/agent.sh`, `lib/vm.sh`), sessions (`lib/session.sh`), the Jira
  pipeline (`lib/pipeline.sh`, `lib/jira.sh`, `lib/github.sh`), the handoff, push and PR
  (`lib/finish.sh`), teams (`lib/teams.sh`, `lib/team_record.py`), routines (`lib/routines.sh`,
  `lib/routine.py`), the run tokens (`lib/llm-token.sh`, `lib/mcp-token.sh`) and the store (`lib/db.sh`).
- **Runs on:** the manager VM (Ubuntu) and a macOS laptop. `lib/config.sh` holds the helpers that
  hide the difference between the two (`_mtime`, `_btime`, `_fsize`, `_epoch_of`, `_free_gb`).
- **Boundary:** the controller is a set of short commands, not a service. Long work runs as a
  detached copy of the CLI: `cmd_task` starts `session-boot`, and the finish command starts
  `session-finish`, each with `nohup` (`fxa-sandbox-ctl`).
- **Settings:** `.env` beside the script, loaded at start. A variable already set in the shell wins
  (top of `fxa-sandbox-ctl`). The global flags `--pipeline <name>` and `--backend tart|gce` come
  before the command (`main`).

### Slack bot

- **What:** a Node app in the separate repo `fxa-agent-bot`. It turns Slack threads into sessions
  and shows their progress.
- **Boundary:** the bot calls the controller as a child process. `src/ctl.js` in the bot repo holds
  every call: `task`, `steer`, `events`, `watch`, `finish --session`, `interrupt`, `answer ask`,
  `session idle-sweep`, `routine tick`.
- **State:** the session record under `FXA_SESSION_DIR` is the state of a session (header of
  `lib/session.sh`). Not verified here: what the bot keeps in its own files (see `src/sessions.js`
  and `src/db.js` in the bot repo).

### Manager VM

- **What:** one GCE VM that runs the controller, the bot, the dashboard, the LLM proxy, the MCP
  gateway and the pass timers. `infra/gce/manager.sh` provisions it and sends
  `infra/gce/manager-setup.sh`, which runs as root and writes the systemd units.
- **Service user:** `fxa` owns the repos, the state and the credentials (`infra/gce/manager-setup.sh`).
- **Units** (all written by `infra/gce/manager-setup.sh`):

| Unit | What it runs |
|---|---|
| `fxa-secrets.service` | `infra/gce/fxa-secrets.sh` at boot: writes the key files and `.env` files from Secret Manager |
| `fxa-agent-bot.service` | the Slack bot |
| `fxa-dashboard.service` | `fxa-sandbox-ctl dashboard` |
| `fxa-llm-proxy.service` | `infra/llm-proxy/proxy.py` |
| `fxa-mcp-gateway.service` | `infra/mcp-gateway/gateway.py` |
| `fxa-pass.timer`, `fxa-pass@<team>.timer` | `infra/gce/claude-job.sh pass`: one pipeline pass for FxA, or for another team |
| `fxa-triage.timer` | `infra/gce/claude-job.sh triage` |
| `fxa-bq-export.timer` | `fxa-sandbox-ctl bq-export` (`lib/bq-export.sh`) |
| `fxa-teams.path` | `infra/gce/teams-reconcile.sh`: starts and stops the `fxa-pass@<team>` timers when the teams index changes |
| `fxa-grafana-iap.service`, `fxa-grafana-mcp.service` | optional: a read-only Grafana MCP server on loopback for the gateway |

- **Operate it** with `skills/fxa-manager/vm.sh` (status, sync, dev, promote, rollback, secret).

### Runners

A runner is the VM where one agent works, as the Linux user `agent`. `lib/vm.sh` selects a backend,
and each backend implements the same functions (`vm_clone`, `vm_exec`, `vm_put`, `vm_pull_tree`,
`vm_delete` and others).

| Backend | File | What it is |
|---|---|---|
| GCE | `lib/vm-gce.sh` | One instance for each run, from the image family `fxa-dev-base` (`packer/fxa-dev.pkr.hcl`). No service account, no external IP, the network tag `fxa-runner`, and a maximum run time after which Google deletes it (`vm_clone`). |
| Firecracker | `lib/vm-firecracker.sh`, `infra/firecracker/` | With `FXA_FC_HOST` set, a runner whose name matches `FXA_FC_NAMES` is a microVM slot on one host. The slot restores a snapshot that already has the FxA stack running. `lib/vm-gce.sh` sources this file, so ssh, put and pull are the GCE ones. |
| Tart | `lib/vm-tart.sh` | A local VM on a macOS laptop. Slack sessions refuse it: `cmd_task` accepts only `gce`. |

Rules for the Firecracker path (`_fc_owns` and `vm_clone` in `lib/vm-firecracker.sh`):

- A runner stays on GCE when it is an Android run, when its team has its own image, when its team
  has no FxA stack, or when it already has a GCE zone file.
- The host runs on demand. A new runner starts a stopped host (`_fc_wake`). The host powers itself
  off when no slot is in use (`infra/firecracker/idle-stop.sh`).
- When the host does not start, or no slot is free, the runner is a GCE instance.
- `infra/firecracker/refresh.sh` rebuilds the snapshot when FxA main moved. A boot waits for a
  running refresh (`_fc_refresh_wait`).

The **answer runner** is one long-lived GCE instance for quick, read-only answers (`lib/answer.sh`).
It has the image's FxA clone, the egress firewall, and proxy and gateway tokens for each question. Its
only git is `infra/answer/fxa-git-ro`, an allowlist of read-only git subcommands.

The image is built by Packer from `packer/scripts/` (`fxa-sandbox-ctl image build`). A team with
`profiles/<team>/image.sh` gets its own image family `fxa-dev-<team>`, built with
`image build --team <team>` from `packer/team.pkr.hcl` (`vm_image_build` in `lib/vm-gce.sh`,
`pipeline_load` in `lib/pipeline.sh`).

### LLM proxy

- **What:** `infra/llm-proxy/proxy.py`, a Python standard-library HTTP server on the manager.
- **Owns:** the Anthropic API key. It is the only process that sends the key (module docstring).
- **Does:** checks the run token, allows only the Messages and Models API (`ALLOWED`), puts the real
  key in the request, streams the answer back, counts the tokens and the cost of each run, and
  refuses a run past its cap. It also applies a team's day and month caps (module docstring).
  A 200 Messages answer with no usage gets a `usage_missing` line in `usage.jsonl`.
- **Vertex mode:** off by default. With `LLM_PROXY_VERTEX_PROJECT` set, the proxy sends Claude calls
  to Vertex AI (`rawPredict` or `streamRawPredict`) with the manager service account's bearer token,
  not the key. Runners do not change (module docstring).
- **State:** `~/.claude/state/llm-proxy/` (`tokens/`, `runs/`, `teams/`, `usage.jsonl`), and usage
  rows in the store through `lib/fxadb.py`.

### MCP gateway

- **What:** `infra/mcp-gateway/gateway.py`, a Python standard-library HTTP server on the manager.
- **Owns:** the upstream MCP credentials. A runner reaches one MCP endpoint with a run token.
- **Does:** serves only the tools of the connectors that the token names, each as
  `<connector>__<tool>`. Each connector has a tool allowlist, argument rules, result deny patterns,
  redaction and a size limit (module docstring). The token also carries a scope: the team's Jira
  projects, repos and Slack channels (`mcp_token_for` in `lib/mcp-token.sh`).
- **Config:** `~/.config/fxa/mcp-gateway.json` on the manager. `infra/mcp-gateway/connectors.example.json`
  shows the format. `infra/mcp-gateway/oauth-login.py` writes the OAuth refresh tokens.

### Dashboard

- **Server:** `dashboard/server.py`, started by `fxa-sandbox-ctl dashboard`. It serves the feeds
  that the controller's `snapshot` command builds (`lib/snapshot.sh`), the stats (`dashboard/stats.py`)
  and a live event stream at `/api/live` (`dashboard/live.py`, on only with `FXA_LIVE=1`).
- **Page:** `dashboard-v2/` is a Vite, React and TypeScript app. The manager does not build it:
  the built `dashboard-v2/dist` is committed, and `server.py` serves it (`V2_DIST`).
- **Access:** `desktop-gateway/main.py` is a Cloud Run service behind IAP. It checks the IAP
  signature, relays `/d/<key>` to a session's desktop (noVNC), shows `/w/<thread>` read-only, and
  sends every other path to the manager's dashboard. `infra/gce/gateway.sh` deploys it.
- **Writes:** the team pages call the controller from `server.py` through `ctl_run` (for example
  `profile test` and `profile secret-set`). A write needs a user that the gateway signed with the dashboard
  HMAC key (`signed_user` in `dashboard/server.py`).

### State

All state is on the host that runs the controller. Nothing durable is on a runner.

| State | Where | Owner |
|---|---|---|
| Session records | `~/.claude/state/agent-sessions/` (`FXA_SESSION_DIR`): `<key>.json`, `<key>.log`, `<key>.boot.tsv`, `<key>.finish.log`, `<key>.turns.jsonl`, `<key>.prompt.md`, saved work (`.patch`, `.bundle`, `.claude.tgz`), `thread-<channel>-<ts>.json` | `lib/session.sh` |
| Pipeline state of a team | `~/.claude/state/<pipeline name>/` (`PIPE_STATE_DIR`; FxA uses `fxa-ai-fixme`): the pass lock, the `PAUSED`, `HOLD-NEW` and `FOCUS` markers, attempt and rebase counters, skip records, launch logs, `errors.jsonl`, `job-costs.jsonl`, transcripts | `lib/pipeline.sh` |
| Jira labels | Jira. The label family is the state machine of a ticket (`pipeline_label_for`, `pipeline_states`) | `lib/jira.sh` |
| Store | `~/.claude/state/fxa.db` (`FXA_DB`), SQLite in WAL mode. Migrations are `lib/db/*.sql`. Bash uses `lib/db.sh`; Python uses `lib/fxadb.py` | `lib/db.sh` |
| Team records | The GCS state bucket, `teams/<name>.json`. The cache is `~/.claude/state/teams/` (`FXA_TEAMS_DIR`): `<name>.json`, `<name>.gen`, `<name>.tested`, prompts in `<name>/`, and `index.json` | `lib/teams.sh` |
| Run tokens | `~/.claude/state/llm-proxy/` and `~/.claude/state/mcp-gateway/` | `lib/llm-token.sh`, `lib/mcp-token.sh` |
| Runner metadata | `logs/` in the repo (`LOG_DIR`): `<name>.meta`, `<name>.zone`, VM logs, ssh keys | `lib/agent.sh`, `lib/vm-gce.sh` |
| Team memory | a private git repo, only when `FXA_MEMORY_REMOTE` is set | `lib/memory.sh` |

The GCS state bucket also holds a mirror of the pipeline state (pushed at each `unlock`,
`pipeline_state_push`), the pause marker (`PIPE_PAUSE_URI`), a backup of the store (`db_backup`)
and a backup of the session folder (`session_backup`). The bucket name comes from the GCE project in
`.env`; it is never written in the repo.

State files have many writers. Before you change how code reads one, find every writer of it
(rule 6 in `skills/fxa-ctl-dev/SKILL.md`).

### Teams and profiles

- A **team record** is one JSON object in the state bucket. `lib/team_record.py` validates it and
  maps it to `KEY<TAB>VALUE` lines. `_pipeline_load_record` in `lib/pipeline.sh` sets each key from
  an allowlist. A record is never sourced as code.
- A **folder team** has `profiles/<name>/profile.conf`. No team has one now.
- FxA loads from the record `fxa`, and `--pipeline fxa-ai-fixme` is an alias of it
  (`skills/fxa-ctl-dev/SKILL.md`, "FxA as a team record").
- Each save of a record checks the team's saved routines against the new record (`routines_broken_by`). A change
  that stops a routine is refused, with the reason. `profile set ... --force` on the CLI saves it.
- A record cannot set a host key: state paths, locks, URIs or credentials (`PIPE_HOST_KEYS` in
  `lib/pipeline.sh`). `pipeline_load` derives those from the team's name.
- The other folders under `profiles/` hold repo code that a record team uses: `boot.sh`, `image.sh`,
  `test.sh` and `skills/`.
- `PRODUCT.md`, section 5, lists what a team record sets.

### Secrets

- Secrets are in Google Secret Manager. On the manager, `infra/gce/fxa-secrets.sh` runs as root at
  boot and writes them to files. No secret is in the disk image or in the repo.
- Each secret goes only to the file of the process that needs it:

| File on the manager | Holds | Read by |
|---|---|---|
| `~/.config/fxa/llm-proxy.env` | the Anthropic API key | the LLM proxy only (`infra/gce/fxa-secrets.check.sh` fails when another file gets it) |
| `~/.config/fxa/mcp-gateway.env` | the upstream MCP tokens, the CircleCI token | the MCP gateway only |
| `~/.config/fxa/github-app.pem` | the GitHub App key | the controller (`lib/github.sh`) and the `gh` shim |
| the bot's `.env` | the Slack tokens, after `bot.env.base` | the bot |
| the controller's `.env` | `ctl.env.base`, and the Jira login line | the controller |
| `~/.circleci/cli.yml` | the CircleCI token | the controller (`lib/circleci.sh`) |
| `~/.config/fxa/dashboard-hmac` | the key that signs dashboard users | the dashboard |

- The `.env` files are rebuilt from `ctl.env.base` and `bot.env.base` at each run of `fxa-secrets`.
  An edit to a `.env` alone is lost.
- A team's own secrets are named in its record, never stored in it (`teams_secret_names`,
  `teams_secret_set` in `lib/teams.sh`).

## Trust boundaries

### What a runner holds

- **No API key.** A runner gets `ANTHROPIC_BASE_URL` (the LLM proxy) and `ANTHROPIC_API_KEY` set to
  a run token. With no proxy configured, the boot fails (`_claude_auth_line` in `lib/agent.sh`).
- **No GitHub write credential.** The host commits, pushes and opens the PR with the GitHub App
  (`lib/finish.sh`, header). For a private repo the runner gets a read token for the clone and the
  pin only, and the boot stops if the host cannot remove it before the agent starts
  (`_runner_git_tokens`, `_runner_git_tokens_drop`, `agent_run` in `lib/agent.sh`).
- **No Jira, Slack or MCP upstream credential.** Tool calls go through the MCP gateway with a run
  token.
- **No cloud identity.** A GCE runner has no service account, and the `agent` user cannot reach
  the metadata server (`vm_clone` in `lib/vm-gce.sh`, `_setup_egress_firewall` in `lib/agent.sh`).
- **Team runtime secrets** are the exception: a team can name secrets that the host writes into a
  runner for its stack (`_team_runtime_secrets` in `lib/agent.sh`).
- The token file ships with the run files, and the host deletes its own copy after the runner has it
  (`_slot_creds_rm`, `_cmd_session_boot`).

### Run tokens

| | LLM token | MCP token |
|---|---|---|
| Made by | `llm_token_for` in `lib/llm-token.sh` | `mcp_token_for` in `lib/mcp-token.sh` |
| Prefix | `fxl_` | `fxm_` |
| Limit | a dollar cap for the run (`FXA_LLM_RUN_CAP_USD`) and the team's day and month caps | a call cap (`FXA_MCP_RUN_CAP_CALLS`), a connector list and a scope |
| Ends | at its expiry (`FXA_LLM_TOKEN_TTL`), at the runner's deadline (`run_tokens_deadline`), or at a revoke (`llm_token_revoke`) | the same (`FXA_MCP_TOKEN_TTL`, `mcp_token_revoke`), and when the run asks for another connector list |

A run that reads untrusted text gets fewer connectors. A pipeline run, a fix round and a dependency
fix run get only the CI connectors (`mcp_ci_only`). An investigation run gets a read-only set
(`mcp_investigate_only`).

### Egress

`_setup_egress_firewall` in `lib/agent.sh` writes the iptables rules in the runner. If it fails,
the agent does not start.

- The `agent` user may reach only the allowlist: `FXA_EGRESS_HOSTS` and `FXA_EGRESS_CIDRS` (defaults
  in `lib/agent.sh`), the team's extra hosts (`_profile_egress_extra`), and GitHub's published ranges.
- Private ranges are dropped for every user, except the LLM proxy's and the MCP gateway's address
  and port.
- Over IPv6 the `agent` user gets loopback only.
- `FXA_EGRESS_BY_NAME=1` allows HTTPS by hostname, through `templates/egress-proxy.py` on the runner, and no
  address. Off by default. Fastly lets an allowed name (`pypi.org`) reach its other customers.
- `FXA_EGRESS_ALLOW_ALL=1` turns the allowlist off. Not verified: whether any host sets it.
- At the network level, `infra/gce/firewall.sh` gives each ingress rule a target: the manager may
  ssh to the runners, and the runner subnets may reach only the proxy and gateway ports on the manager.

### Other hardening at boot

`agent_run` in `lib/agent.sh` applies these before the agent starts, and stops the boot if they fail:
password ssh off (`_harden_ssh`), sudo cut down to a short list (`_restrict_sudo`), a key for this
agent only (`_install_ssh_key`). Host git never runs a hook from a runner's tree (`GIT_CONFIG_*` in
`lib/config.sh`).

### Untrusted text

Text from Jira, PR comments, CI logs and runners is data. The controller puts it in a fence with a
random nonce before it reaches a prompt (for example `_cmd_session_boot` in `fxa-sandbox-ctl`, and
the precheck fence in `infra/gce/claude-job.sh`).

### Who may ask the host to act

An agent can end a turn with `host: <action>` lines. The host runs one only when a team admin
started the turn and that admin's own words name the action and its target; otherwise a team admin
allows it on a card (`lib/asks.sh`, header).

### What the host refuses to ship

`lib/finish.sh` holds the guards that run before a push: CI and host tooling files
(`_finish_tooling_guard`) and personal data (`_finish_pii_guard`, `lib/pii_guard.py`). The checks of
one repo are in `repos/<owner>__<name>/finish.sh`: for FxA, frozen paths (`_finish_check_frozen`) and
migrations (`_finish_check_migrations`).
`VM_AGENT_GUIDE.md`, section 4, tells the agent the same list.

## Where things are

| Concept | Path |
|---|---|
| CLI entry, command dispatch, usage | `fxa-sandbox-ctl` (`main`, `usage`) |
| Constants, portability helpers, GCE defaults | `lib/config.sh` |
| Runner boot, hardening, egress firewall, Claude config | `lib/agent.sh` |
| VM backends | `lib/vm.sh`, `lib/vm-gce.sh`, `lib/vm-firecracker.sh`, `lib/vm-tart.sh` |
| Agent runtimes (Claude Code, Codex) | `lib/runtime-claude.sh`, `lib/runtime-codex.sh` |
| Slack sessions: record, turns, pause, resume, save | `lib/session.sh`; `cmd_task`, `_cmd_session_boot`, `cmd_steer`, `cmd_events`, `_cmd_session_finish` in `fxa-sandbox-ctl` |
| Several repos in one session | `lib/trees.sh` |
| Several branches or PRs in one thread | `lib/targets.sh` |
| Host actions an agent asks for | `lib/asks.sh` |
| Quick answers | `lib/answer.sh`, `infra/answer/fxa-git-ro` |
| Pipeline settings, lock, pause, skips, counters | `lib/pipeline.sh` |
| Pipeline commands (`precheck`, `launch`, `label`, `jira`) | `cmd_precheck`, `cmd_launch`, `cmd_label`, `cmd_jira` in `fxa-sandbox-ctl` |
| Jira reads and writes | `lib/jira.sh`, `lib/jira_adf.py` |
| GitHub: App token, PR state, drain, feedback, conflicts | `lib/github.sh` |
| CI digests | `lib/circleci.sh` |
| Handoff, commit, push, PR, ship guards | `lib/finish.sh`, `templates/handoff.schema.json` |
| Pool slots (worktrees) | `lib/worktree.sh` |
| Teams | `lib/teams.sh`, `lib/team_record.py`, `profiles/`, `skills/team-catalog.txt` |
| Routines | `lib/routines.sh`, `lib/routine.py`, `templates/routines/` (the starts of the New routine form: code, performance, security and UX review, and QA exploration). A QA run's tickets get the screenshots and videos that the run names for each finding: the host reads them from the runner and uploads them |
| Run tokens | `lib/llm-token.sh`, `lib/mcp-token.sh` |
| LLM proxy | `infra/llm-proxy/proxy.py` |
| MCP gateway | `infra/mcp-gateway/gateway.py` |
| Store | `lib/db.sh`, `lib/db/*.sql`, `lib/fxadb.py` |
| Errors and alerts | `lib/errors.sh`, `lib/alerts.sh` |
| Nightly test launch of each team, on the GCE image | `teams_nightly` in `lib/teams.sh` |
| Cost and run telemetry, BigQuery export | `lib/telemetry.sh`, `lib/bq-export.sh` |
| Team memory | `lib/memory.sh` |
| Dashboard feeds | `lib/snapshot.sh`, `dashboard/` |
| Dashboard page | `dashboard-v2/` (`dist/` is committed) |
| IAP gateway and session desktops | `desktop-gateway/`, `infra/gce/gateway.sh`, `templates/desktop-setup.sh` |
| Manager VM setup | `infra/gce/manager.sh`, `infra/gce/manager-setup.sh` |
| Secrets on the manager | `infra/gce/fxa-secrets.sh` |
| The pass and triage jobs | `infra/gce/claude-job.sh`, `skills/fxa-ai-fixme/` |
| Team pass timers | `infra/gce/teams-reconcile.sh` |
| Network firewall | `infra/gce/firewall.sh`, `infra/gce/setup.sh` |
| Firecracker host | `infra/firecracker/` (`fc`, `host-setup.sh`, `refresh.sh`, `idle-stop.sh`) |
| Runner image | `packer/fxa-dev.pkr.hcl`, `packer/team.pkr.hcl`, `packer/scripts/` |
| Files sent to a runner | `templates/`, `hooks/`, `agents/`, `skills/` (a runner gets only an allowlist of skills, `_vm_skill_allowlist` in `lib/agent.sh`) |
| What the agent is told | `VM_AGENT_GUIDE.md`, `guide/session.md`, `guide/pipeline.md` |
| Operate the manager, deploy | `skills/fxa-manager/vm.sh`, `skills/fxa-ctl-dev/ship.sh` |
| Checks | `lib/*.check.sh` and the `*.check.sh`, `*.check.py`, `*_test.py` files beside the code; run them with `skills/fxa-ctl-dev/test.sh` |
| Evals | `evals/`, `skills/fxa-ctl-dev/eval.sh` |
