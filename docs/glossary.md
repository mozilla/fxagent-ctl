# Glossary

One line for each term, with the code that defines it. `PRODUCT.md`, section 10, has the product
words; this page has the terms you meet in the code. Use one term for one thing.

| Term | Meaning | Where |
|---|---|---|
| Controller | The bash CLI `fxa-sandbox-ctl` and its libraries. It boots runners, runs the pipeline and ships PRs. | `fxa-sandbox-ctl`, `lib/` |
| Bot | The Slack bot, a Node app in the `fxa-agent-bot` repo. It calls the controller. | `src/ctl.js` in the bot repo |
| Manager | The VM that runs the controller, the bot, the dashboard, the LLM proxy, the MCP gateway and the timers. | `infra/gce/manager-setup.sh` |
| Host | The machine that runs the controller: the manager, or a laptop. It holds the credentials that a runner does not. | `lib/finish.sh` |
| Runner | The VM where one agent works as the user `agent`: a GCE instance, a Firecracker slot, or a Tart VM on a laptop. | `lib/vm.sh`, `lib/agent.sh` |
| Answer runner | One long-lived, read-only runner that gives quick answers. | `lib/answer.sh` |
| Session | One runner and one agent conversation that a person steers, with the key `agent-<hex>`. Its record is the file `<key>.json`. | `lib/session.sh`, `cmd_task` |
| Thread | A Slack thread, `<channel>:<ts>`. It can hold several sessions over time, and it keeps the PR and the notes between them. | `thread_get`, `thread_set` in `lib/session.sh` |
| Turn | One agent run inside a session: the first prompt, or one resumed prompt after a reply. | `_session_turn` in `lib/session.sh` |
| Target | A branch that a thread works on, and its PR when it has one. One target is current. | `lib/targets.sh` |
| Tree | One repo checkout in a runner, for a session with several repos. | `lib/trees.sh` |
| Run | One start of an agent with its own run name. The name is the session key for a session, the ticket's branch name for a pipeline launch, and a unique name for a pass job. Tokens and cost rows belong to a run. | `llm_token_for` in `lib/llm-token.sh`, `infra/gce/claude-job.sh` |
| Run token | A short-lived token that a run holds in place of a real credential. `fxl_` for the LLM proxy (dollar cap), `fxm_` for the MCP gateway (call cap, connectors, scope). | `lib/llm-token.sh`, `lib/mcp-token.sh` |
| LLM proxy | The one process that holds the Anthropic API key. It checks the run token, forwards the call and counts the cost. | `infra/llm-proxy/proxy.py` |
| MCP gateway | The one process that holds the upstream MCP credentials. It serves read-only tools to a run token. | `infra/mcp-gateway/gateway.py` |
| Connector | One upstream tool source of the MCP gateway (for example `jira` or `github-ci`). A token names the connectors that its run may use. | `infra/mcp-gateway/connectors.example.json` |
| Slot (pool slot) | A git worktree on the host (`fxa-auto`, `fxa-auto-2`, ...) that a pipeline launch puts its ticket's branch in. | `lib/worktree.sh` |
| Slot (Firecracker slot) | One microVM position on the Firecracker host, restored from the snapshot. | `infra/firecracker/fc`, `lib/vm-firecracker.sh` |
| Snapshot (Firecracker) | The saved memory and disk of a guest with the FxA stack running. A slot restores it. | `infra/firecracker/refresh.sh` |
| Snapshot (dashboard) | The pipeline and runner state as JSON, from the `snapshot` command. | `lib/snapshot.sh` |
| Image | The GCE image family that a runner boots from: `fxa-dev-base`, or `fxa-dev-<team>` for a team with its own image. | `packer/`, `vm_image_build` in `lib/vm-gce.sh` |
| Pipeline | The ticket-to-PR automation for one team's Jira queue. The flag `--pipeline <name>` selects the team's settings for any command. | `lib/pipeline.sh` |
| Pass | One timed job for one team. It reconciles the tickets in flight and launches new ones. One pass at a time for each team (the pass lock). | `infra/gce/claude-job.sh`, `skills/fxa-ai-fixme/SKILL.md` |
| Precheck | The shell half of a pass. It applies the changes that need no judgment and lists the rest. | `cmd_precheck` |
| Launch | The start of one agent for one ticket, in the background. | `cmd_launch`, `cmd_jira` |
| Round | One more automatic run on a ticket or session that already has a PR: a CI fix, a review round or a rebase round. Each kind has a cap. | `_FXA_ROUND_CAP`, `_FXA_REBASE_CAP`, `_FXA_ADMIN_ROUND_CAP` in `lib/pipeline.sh` |
| Label state | The state of a ticket, held as a Jira label: `public` (queued), `inflight`, `done`, `blocked`, `merged`, `rejected`, `diff`. | `pipeline_states`, `pipeline_label_for` in `lib/pipeline.sh` |
| Skip | A recorded decision not to launch a queued ticket, with one comment. The ticket is judged again when it changes. | `pipeline_skip`, `pipeline_skip_changed` in `lib/pipeline.sh` |
| Handoff | The file `.fxa-auto-done.json` that an agent writes when its change is ready: the branch, the PR title and the PR body. | `templates/handoff.schema.json`, `lib/finish.sh` |
| Ship | The host's push of a branch, and the open or update of a PR. | `finish_push_and_pr` in `lib/finish.sh` |
| Host action (ask) | A `host: <action>` line at the end of an agent's turn. The host runs it only with a team admin's say. | `lib/asks.sh` |
| Team | A group with its own repos, access, tools and budget. | `PRODUCT.md`, section 5 |
| Team record | A team's JSON config in the state bucket (`teams/<name>.json`), validated and never sourced as code. | `lib/team_record.py`, `lib/teams.sh` |
| Folder team | A team whose settings are in `profiles/<name>/profile.conf`. No team is one now. | `pipeline_folder_teams` in `lib/pipeline.sh` |
| Profile | The settings of one team as the controller loads them: the `PIPE_*` variables, from a team record or a `profile.conf`. | `pipeline_load` in `lib/pipeline.sh` |
| Generation | The version number of a team record in the bucket. A write must name the generation it replaces. | `_teams_write` in `lib/teams.sh` |
| Draft / active / disabled | The status of a team record. A team turns active only after `profile test` passes at its generation. | `teams_status` in `lib/teams.sh` |
| Team admin | A person that a team record lists as admin. An admin can use every control in the team's threads and can allow host actions. | `lib/team_record.py`, `lib/asks.sh` |
| Operator | The platform owner, who holds the secrets, the access lists and the promote. | `skills/fxa-ctl-dev/SKILL.md` |
| Routine | A team's scheduled prompt, set in the dashboard and kept in the store. | `lib/routines.sh`, `lib/routine.py` |
| Routine run | One run of a routine: a session with `source` `routine` that takes its settings from its row. | `cmd_task`, `lib/routines.sh` |
| Tick | The bot's periodic call of `routine tick`, which claims the routine runs that are due. | `lib/routines.sh` |
| Store | The SQLite file `fxa.db` that the controller, the bot, the proxy, the gateway and the dashboard share. | `lib/db.sh`, `lib/fxadb.py` |
| State dir | The folder of a team's pipeline state on the host (`PIPE_STATE_DIR`). | `lib/pipeline.sh` |
| State bucket | The GCS bucket with the team records, the mirror of the state dir, the pause marker and the backups. | `lib/teams.sh`, `pipeline_state_push` in `lib/pipeline.sh` |
| Stack | The services that a team's code needs in a runner. The FxA stack is the default; a team can have none. | `PIPE_NO_STACK` in `lib/agent.sh`, `skills/fxa-stack/` |
| Guide | The text that tells the agent in a runner how the sandbox works. | `VM_AGENT_GUIDE.md`, `guide/`, `vm_guide_build` in `lib/agent.sh` |
| Egress firewall | The iptables rules in a runner that limit what the `agent` user can reach. | `_setup_egress_firewall` in `lib/agent.sh` |
| Untrusted text | Text from Jira, a PR, CI or a runner. The controller fences it with a nonce before an agent reads it. | `_cmd_session_boot`, `infra/gce/claude-job.sh` |
| Live | The real bot and controller on the manager, on the committed code of `main`. | `skills/fxa-manager/vm.sh` |
| Dev bot | The test copy of the bot and the controller on the manager, deployed from a laptop's working trees with `vm.sh dev`. | `skills/fxa-manager/vm.sh` |
| Ship to dev | `ship.sh`: push `main` in both repos, then `vm.sh dev`. | `skills/fxa-ctl-dev/ship.sh` |
| Promote | `vm.sh promote`: deploy `main` to live, only when it is exactly what the dev bot ran. | `skills/fxa-manager/vm.sh` |
| Rollback | `vm.sh rollback`: put live back on the commits that the last promote replaced. | `skills/fxa-manager/vm.sh` |
| Kill switch | `sessions pause` for Slack sessions and `pause` for a pipeline. Each writes a marker that every host reads. | `sessions_pause` in `lib/session.sh`, `pipeline_pause` in `lib/pipeline.sh` |
| Check | A test script beside the code it tests (`*.check.sh`, `*.check.py`, `*_test.py`). | `skills/fxa-ctl-dev/test.sh` |
