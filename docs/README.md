# fxa-sandbox-ctl documentation

This folder is the one place for the architecture, the main flows and the terms of the project.
Start here.

## What this is

`fxa-sandbox-ctl` is the controller of FxA Agent. FxA Agent is an AI engineer teammate: a person
asks for work in Slack, or labels a Jira ticket, and an agent does the work in a sandbox VM (a
runner) and ships a draft pull request, a diff or an answer. `PRODUCT.md` gives the product goals.

The controller is a bash CLI (`fxa-sandbox-ctl`, libraries in `lib/`). It boots runners, loads
teams, runs the Jira pipeline, and pushes branches and opens PRs with its own credentials. This
repo also holds the services that run beside it on the manager VM: the dashboard, the LLM proxy
and the MCP gateway. The Slack bot is a second repo (`fxa-agent-bot`) that calls this CLI.

## Map of the docs

| Doc | What it answers |
|---|---|
| [architecture.md](architecture.md) | Which components exist, what each one owns, what a runner can and cannot reach, and where each thing is in the tree. |
| [flows.md](flows.md) | How the main flows run, each with a diagram: a Slack session, a pipeline pass, a runner boot and its auth, a deploy, a secrets refresh, team onboarding. |
| [glossary.md](glossary.md) | The project's terms, one line each. |
| [diagrams/](diagrams/) | Old PNG renders. See "Known stale" below. |

## Where other knowledge is

These files stay where they are, because skills and code outside this folder link to them.

| Topic | File |
|---|---|
| Product goals, principles, decisions already taken, what a team record sets | `PRODUCT.md` |
| CLI commands, `.env`, the MCP gateway config, troubleshooting | `README.md` (parts are stale, see below) |
| The Jira pipeline in detail: stages, caps, state on disk | `AI_FIXME_PIPELINE.md` |
| The pass rules that the pass agent follows | `skills/fxa-ai-fixme/SKILL.md`, with `launch.md`, `admission.md`, `feedback.md`, `INCIDENTS.md` |
| What the agent in a runner is told | `VM_AGENT_GUIDE.md`, then `guide/session.md` or `guide/pipeline.md` (`vm_guide_build` in `lib/agent.sh` joins them) |
| The bot's voice | `guide/voice.md` |
| Dashboard design rules | `guide/dashboard-design.md` |
| How to change, test and ship this repo and the bot | `skills/fxa-ctl-dev/SKILL.md` |
| How to operate the manager VM | `skills/fxa-manager/SKILL.md` |
| Why a Slack session failed | `skills/fxa-session-debug/SKILL.md` |
| The skills a runner gets | `skills/*/SKILL.md`, and `skills/team-catalog.txt` for the skills a team may name |
| The Slack bot | the `fxa-agent-bot` repo (`README.md`, `src/`, `e2e/scenarios/`) |

## How to keep docs current

1. Architecture and flows live in `docs/`. Do not describe a flow in a second place. Link to it.
2. A code comment holds only the local why: the reason for one line or one function that the code
   does not show. A comment does not describe a flow, a history or a ticket.
3. Update the doc in the same change that alters a flow, a component boundary or a trust rule.
4. State only what the code does, and cite the path (and the function where useful), so a reader
   can check the claim.
5. When you are not sure, write "not verified" and say what to check. Do not guess.
6. Write a new diagram as a Mermaid block in the Markdown. GitHub renders it, and it diffs as text.
7. When a doc is out of date and you cannot fix it now, add it to "Known stale" below.
8. When the code and a doc disagree, the code is the fact.

## Known stale

These were compared with the code on 2026-12-13. Do not use them as the current design.

| File | What is out of date |
|---|---|
| `docs/diagrams/1-lifecycle.png`, `docs/diagrams/1-lifecycle-lr.png` | Rendered on 2026-09-01 and not rendered again. They name a `fixme.sh` tool that is not in the repo (the CLI is `fxa-sandbox-ctl`). They show a goal limit of 4100 characters (`runtime_prompt_max_chars` in `lib/runtime-claude.sh` gives 4000). They show no rebase round, no `ai-fixme-diff` end and no automatic relabel of a launch error. Use the pipeline diagrams in [flows.md](flows.md). |
| `docs/diagrams/2-state-machine.png` | Rendered on 2026-09-01. It has no `ai-fixme-diff` state (`pipeline_states` in `lib/pipeline.sh`), no rebase round and no admin round. It says that an inflight ticket owns a slot; on GCE a ticket owns a slot only while its runner is up (`skills/fxa-ai-fixme/SKILL.md`, step 3). |
| `README.md`, "Set up authentication" and "Claude Auth" | They tell you to give the runner a `CLAUDE_CODE_OAUTH_TOKEN`. The code gives a runner only a run token for the LLM proxy, and fails without the proxy (`_claude_auth_line` in `lib/agent.sh`). |
| `README.md`, first paragraph and "Architecture" | They describe a macOS host with Tart VMs as the system. Tart is still a backend (`lib/vm-tart.sh`), but Slack sessions run on GCE only (`cmd_task` in `fxa-sandbox-ctl`), and the product runs on the manager VM. See [architecture.md](architecture.md). |
| `README.md`, "File Structure" | The tree is incomplete: it lists `packer/scripts` only to `12-gce-startup.sh`, and it has no `profiles/`, `infra/`, `dashboard-v2/`, `desktop-gateway/` or `hooks/`. Use the table in [architecture.md](architecture.md). |
| `AI_FIXME_PIPELINE.md`, section 6 "Scheduling" | It gives the Claude Code cron loop the same weight as the systemd timers. On the manager the timers run the pass (`infra/gce/manager-setup.sh`, `infra/gce/claude-job.sh`). Not verified: whether anyone still uses the cron loop (`skills/fxa-ai-fixme/SCHEDULING.md`). |
| `AI_FIXME_PIPELINE.html`, `AI_FIXME_PIPELINE.canvas.md` | Generated copies of `AI_FIXME_PIPELINE.md`. The HTML was last built on 2026-10-20, before later edits of the source. Build them again (`build-pipeline-html.py`, `build-canvas-md.py`) before you share them. |
| `skills/fxa-manager/vm.sh`, usage text | It gives 120 s as the default of `FXA_PROMOTE_WATCH_S`. The `promote` code uses 30. |
| `PRODUCT.md`, team record key `boot` | It names boot scripts at `boot/<name>.sh`, and `_gce_profile_boot` in `lib/agent.sh` reads that path for a record with a pinned boot script. This tree has no `boot/` folder. The team boot scripts here are `profiles/<team>/boot.sh`, which the same function ships when the record pins none. Not verified: whether a live record pins a `boot/` script. |
