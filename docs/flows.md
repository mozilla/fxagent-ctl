# Flows

This page shows the main flows. Each one has a diagram and a short numbered text, and each step
names the code that does it. [architecture.md](architecture.md) describes the components.
[glossary.md](glossary.md) defines the terms.

Function names without a file are in the entry script `fxa-sandbox-ctl`.

1. [A Slack session, from mention to Open PR](#1-a-slack-session-from-mention-to-open-pr)
2. [A Jira pipeline pass](#2-a-jira-pipeline-pass)
3. [A runner's boot and its auth to Claude](#3-a-runners-boot-and-its-auth-to-claude)
4. [Deploy: dev, promote, rollback](#4-deploy-dev-promote-rollback)
5. [Secrets refresh](#5-secrets-refresh)
6. [Team onboarding](#6-team-onboarding)

## 1. A Slack session, from mention to Open PR

```mermaid
sequenceDiagram
  actor P as Person
  participant B as Slack bot
  participant C as Controller
  participant R as Runner
  participant G as GitHub

  P->>B: mention in a thread
  opt the request reads like a question
    B->>C: answer ask
    C->>R: one read-only turn on the answer runner
    C-->>B: answer, or an upgrade request
  end
  B->>C: task --source slack --id agent-xxxx
  C->>C: write the session record, start session-boot detached
  C->>R: boot, harden, start the agent with the request
  loop each turn
    B->>C: events (poll) and watch (stream)
    C->>R: read the transcript
    C-->>B: steps, questions, turn end
    P->>B: reply
    B->>C: steer
    C->>R: resumed turn, or queue the message mid-turn
  end
  P->>B: Open PR
  B->>C: finish --session
  C->>R: wrap-up turn, the agent writes the handoff file
  C->>R: handoff check, then copy the tree to the host
  C->>G: one commit, push, draft PR (GitHub App)
  C-->>B: pr event
  Note over B,C: idle sweep: save the work, delete the runner
```

1. **Mention.** A person mentions the bot in a Slack thread. The bot checks who may start a session
   for which team. Not verified here: that logic is in the bot repo (`src/access.js`, `src/app.js`).
2. **Quick answer (optional).** For a request that reads like a question, the bot calls
   `answer ask` first (`src/ctl.js` in the bot repo). `answer_ask` in `lib/answer.sh` runs one turn
   on the answer runner and returns JSON with the answer. When the agent ends with an `@@upgrade`
   line, the bot starts a session and passes the findings (`task --findings-file`). Not verified
   here: how the bot decides that a request is a question (`src/answer.js` in the bot repo).
3. **Start.** The bot runs `task --source slack --id agent-<hex> --owner <user> --prompt-file <f>`.
   `cmd_task` refuses a start when sessions are paused (`sessions_paused`), when the backend is not
   `gce`, or when the count of live sessions is at the cap (`_session_cap`, `FXA_SESSION_MAX`).
   Routine runs do not count there: they have their own limit (`_routine_cap`, `FXA_ROUTINE_MAX`, 2). It
   writes the session record with state `starting`, carries over the thread's open PR when there
   is one, and starts `session-boot` as a detached process.
4. **Boot.** `_cmd_session_boot` fetches the base branch, writes the request into
   `.fxa-jira-context.md` inside a nonce fence, adds a named ticket or CI failure as untrusted text,
   and calls `agent_run`. Flow 3 gives the boot itself. On success the state is `active`.
5. **Turns.** The bot polls `events <key> --since <n>` and streams `watch <key>`. Both read the
   agent's transcript on the runner (`cmd_events`, `_session_watch` in `lib/session.sh`).
6. **Steer.** A reply becomes `steer <key> --message-file <f>`. `cmd_steer` runs one resumed turn
   (`_session_turn` in `lib/session.sh`), or queues the message when a turn is open. A queued message
   also goes to `/workspace/.fxa-steer/`, where the hook `hooks/fxa-steer.sh` shows it to the
   running agent.
7. **Open PR.** The bot runs `finish --session <key>` (`--no-pr` for Push branch). The controller
   starts `session-finish` detached. `_session_finish_one` then does this:
   1. It runs one wrap-up turn (`_session_wrapup_prompt`). The agent writes the handoff file
      `.fxa-auto-done.json` (`templates/handoff.schema.json`).
   2. It runs the handoff check in the runner (`skills/fxa-vm-handoff/check.sh`). A problem gets
      one repair turn.
   3. It copies the work to a temporary worktree on the host (`session_checkout`).
   4. `finish_push_and_pr` in `lib/finish.sh` runs the ship guards, makes one commit, pushes with the
      GitHub App, and opens or updates a draft PR.
   5. It stores `pr_url` in the session record and the thread record. The next `events` call returns
      a `pr` event (`_session_announce`), and the bot shows the PR card.
8. **After Open PR.** The session stays `active`, so the person can ask for more changes. A later
   Open PR updates the same PR. Not verified here: how the bot follows the PR's CI and reviews
   (see `src/poll.js` in the bot repo and `PRODUCT.md`, section 4).
9. **Idle.** The bot calls `session idle-sweep` on a timer. `session_idle_sweep` in `lib/session.sh`
   pauses a session that is idle past `FXA_SESSION_IDLE_SECONDS`: it saves the change, the
   conversation and the media (`_session_save`), then deletes the runner. A reply starts a new
   session with `--resume-from`, which restores the saved work.

Session states in the record: `starting`, `active`, `wrapping`, `paused`, `stopped`, `failed`
(set in `fxa-sandbox-ctl` and `lib/session.sh`). `cmd_task` also accepts `pr_open` on an old record.

A routine run uses the same flow with `task --source routine --routine-run <id>`. It takes its
owner, prompt, repos and connectors from its row in the store, never from options (`cmd_task`).
The bot's `routine tick` claims the due runs (`lib/routines.sh`).

## 2. A Jira pipeline pass

A pass is one timed job for one team. It moves the team's tickets forward and never waits for a VM
or for CI. The Jira label of a ticket is its state. Nothing in the pipeline merges or approves a PR.

### Ticket states

`pipeline_label_for` in `lib/pipeline.sh` builds each label from the team's prefix (`ai-fixme` for
FxA). `label <KEY> <state>` (`cmd_label`) sets one label and removes the others of the family.

```mermaid
stateDiagram-v2
  [*] --> queued: a person adds the label
  queued --> queued: admission skip, the label stays
  queued --> inflight: the pass labels and launches
  inflight --> queued: launch died before the agent started
  inflight --> done: PR open and CI green
  inflight --> blocked: stalled, dead runner, launch error, refused ship
  inflight --> diff: the team opens no PR
  done --> inflight: fix round for review comments or red CI
  done --> blocked: a round cap is reached
  done --> merged: the PR merged
  done --> rejected: the PR closed without a merge
  blocked --> done: rounds-give
  blocked --> inflight: launch-now by a team admin
  merged --> [*]
  rejected --> [*]
  diff --> [*]
```

| State | Label (FxA) | Meaning |
|---|---|---|
| `public` (queued) | `ai-fixme` | In the queue. |
| `inflight` | `ai-fixme-inflight` | An agent runs, or the PR is open and CI is not green. |
| `done` | `ai-fixme-done` | The PR is open and green. It waits for a person's review. |
| `blocked` | `ai-fixme-blocked` | A person must act. `cmd_label` records a kind (`stalled`, `dead_vm`, `attempts`, `rounds`, `rebases`, `refused_ship`, `frozen`, `launch_error`, `operator`) and a reason. |
| `merged` | `ai-fixme-merged` | The PR merged. `label <KEY> merged` also assigns the ticket, adds it to the sprint and moves it to Done. |
| `rejected` | `ai-fixme-rejected` | The PR closed without a merge. |
| `diff` | `ai-fixme-diff` | A team with `PIPE_PR_OPEN=0`: the run ended as a patch for a person to review (`finish_diff_only` in `lib/finish.sh`). |

The table and the transitions follow `skills/fxa-ai-fixme/SKILL.md` ("State machine", "Reconcile
table") and `pipeline_states`. A team that takes secret tickets uses `ai-fixme-private-<state>` labels.

A **round** is one more automatic run on a ticket that already has a PR. Each kind has its own
counter and cap in `lib/pipeline.sh`: a CI fix or review round (`_FXA_ROUND_CAP`), a round that a
team admin's comment starts (`_FXA_ADMIN_ROUND_CAP`), and a rebase round (`_FXA_REBASE_CAP`). A team
record can change the review caps (`pr.review_rounds`, `pr.admin_review_rounds`).

### One pass

```mermaid
flowchart TD
  timer["fxa-pass.timer or fxa-pass@team.timer"] --> job["infra/gce/claude-job.sh pass"]
  job --> pre["fxa-sandbox-ctl precheck (shell, no model)"]
  pre --> q{"quiet, locked or paused?"}
  q -->|yes| stop["print the line and exit"]
  q -->|no| lock["take the pass lock, read the state in parallel"]
  lock --> model["claude -p with the fxa-ai-fixme skill and precheck's output in a fence"]
  model --> judge["judge each line: admit or skip, reconcile, feedback"]
  judge --> launch["label KEY inflight, then launch KEY slot"]
  launch --> bg["launcher in the background (flow below)"]
  judge --> report["pass-report, cost row, unlock, state push"]
```

1. **Timer.** `fxa-pass.timer` (FxA) and `fxa-pass@<team>.timer` (another team) start
   `infra/gce/claude-job.sh pass` with `FXA_PIPELINE` set to the team. The schedule is in
   `infra/gce/manager-setup.sh`. `infra/gce/teams-reconcile.sh` starts and stops the timers of
   record teams from the teams index.
2. **Precheck.** The job runs `fxa-sandbox-ctl precheck` in shell first. `cmd_precheck` takes the
   lock, applies the changes that need no judgment (a merged PR to `merged`, a closed PR to
   `rejected`, a green PR to `done`, a lockfile-only conflict fix, a stopped stray runner), sweeps
   review feedback, and prints only the lines that need judgment. When it prints `quiet`, `locked`
   or `paused`, the job ends and no model turn is paid.
3. **Model turn.** The job takes the pass lock (`pipeline_lock`), reads `newtickets`, `focus`,
   `freeslots`, `launchcap`, `queue`, `inflight` and `done-keys` in parallel, and runs `claude -p`.
   The prompt holds the `fxa-ai-fixme` skill, the needed parts (`launch.md`, `admission.md`,
   `feedback.md`) and precheck's output inside a nonce fence. The job reaches Claude through the
   LLM proxy with its own run token, and the MCP gateway with a token for three connectors.
4. **Judgment.** The pass agent follows `skills/fxa-ai-fixme/SKILL.md`. For a queued ticket it
   admits or skips (`skip`, `hold`). For an admitted ticket it grounds the ticket against
   `origin/<base>` (`ground`), labels it `inflight` and runs `launch <KEY> <slot>`.
5. **End.** The job prints `pass-report`, appends a row to `job-costs.jsonl`, revokes its tokens
   and releases the lock. `pipeline_unlock` pushes the state dir to the bucket.

The kill switch is `fxa-sandbox-ctl pause "<reason>"`. `pipeline_lock` refuses while the `PAUSED`
marker exists, and the marker is also written to the bucket, so it holds on every host
(`pipeline_pause` in `lib/pipeline.sh`).

### One launch

`cmd_launch` starts `fxa-sandbox-ctl jira <KEY>` in the background and returns at once. `cmd_jira`
then runs the whole ticket:

1. `worktree_prepare_for_issue` in `lib/worktree.sh` puts the ticket's branch in a pool slot.
2. `agent_run` boots a runner (flow 3). The agent works from a goal that `cmd_jira` renders.
3. `finish_attach_and_wait` in `lib/finish.sh` waits for the handoff file.
4. `finish_push_and_pr` commits, pushes and opens the PR. A team with `PIPE_PR_OPEN=0` gets
   `finish_diff_only`.
5. `finish_watch_ci` follows CI. The launch log in the state dir records each step, and
   `progress <KEY>` reads it (`pipeline_progress`). A later pass reconciles the ticket from that log.

A pipeline run reads untrusted ticket text, so its MCP token names only the CI connectors
(`mcp_ci_only` in `lib/mcp-token.sh`).

## 3. A runner's boot and its auth to Claude

```mermaid
sequenceDiagram
  participant C as Controller
  participant R as Runner
  participant X as LLM proxy
  participant A as Anthropic API

  C->>R: vm_clone (GCE instance, or a Firecracker slot)
  C->>R: wait for ssh and the image's services
  par
    C->>R: pin the tree to the exact commit
  and
    C->>R: harden ssh and sudo, install the agent's key, write the agent config
  end
  C->>C: llm_token_for(run): make the run token, write the auth file
  C->>R: remove the read tokens, apply the egress firewall
  C->>R: ship the run files (prompt, context, auth file)
  C->>R: start the agent in a screen session
  R->>R: the launch script sources the auth file and deletes it
  R->>X: model call with the run token
  X->>X: check the token, the path and the caps
  X->>A: the same call with the real API key
  A-->>X: streamed answer
  X-->>R: streamed answer, usage counted
```

`agent_run` in `lib/agent.sh` runs these steps in order. A failed security step deletes the runner.

1. **Create.** `vm_clone` creates the runner. On GCE this is a new instance from the image family.
   With the Firecracker host configured, `vm_clone` in `lib/vm-firecracker.sh` restores a slot from
   the snapshot, and falls back to GCE when it cannot.
2. **Wait.** `vm_wait_ready`, then `_wait_for_infra` (the image's boot unit starts the services).
3. **Pin.** On GCE the runner's clone is moved to the exact commit of the run
   (`_gce_pin_runner_tree`, or `_trees_pin` for a session with several repos). This runs beside
   step 4. For a private repo the runner holds a read token for this step only (`_runner_git_tokens`).
4. **Harden and configure.** `_disable_proxy_in_vm`, `_harden_ssh`, `_restrict_sudo`,
   `_install_ssh_key`, then the current agent guide (`vm_guide_build`) and the agent's config
   (`runtime_setup_config`).
5. **Auth.** `runtime_inject_auth` writes `.fxa-auto-token` into the run files. Its content comes
   from `_claude_auth_line`: `ANTHROPIC_BASE_URL` set to the LLM proxy, `ANTHROPIC_API_KEY` set to
   the run token from `llm_token_for`, and the MCP gateway's URL and token when the run has
   connectors (`mcp_auth_lines`). With no proxy configured, this step fails and no runner starts.
6. **Close the network.** `_runner_git_tokens_drop` removes the read tokens. `_setup_egress_firewall`
   applies the iptables rules and checks them. If either fails, the runner is deleted.
7. **Team setup.** A team's runtime secrets (`_team_runtime_secrets`) and its boot script
   (`_gce_profile_boot`), which runs in the background while the agent reads the code.
8. **Start.** `_put_run_files` ships the prompt, the context and the auth file. The host deletes
   its copy of the auth file (`_slot_creds_rm`). `_launch_in_screen` starts the agent in a screen
   session. The launch script sources the auth file and deletes it.
9. **Model calls.** The agent sends each call to the LLM proxy with the run token.
   `infra/llm-proxy/proxy.py` checks the token and its expiry, allows only the Messages and Models
   API, checks the run's cap and the team's caps, replaces the token with the real key, and
   streams the answer. It adds the cost to the token file and writes a usage row.
10. **End.** `agent_stop` deletes the runner. The token is revoked (`llm_token_revoke`,
    `mcp_token_revoke`). A GCE runner that Google deletes at its run limit has a token deadline
    10 minutes after that limit, so the token ends without a revoke (`vm_clone` in `lib/vm-gce.sh`,
    `run_tokens_deadline` in `lib/llm-token.sh`).

A later turn of a session writes the credential again with the same token: a session keeps one
LLM token for its life (`llm_token_for`).

## 4. Deploy: dev, promote, rollback

The manager has two copies of the code. **Live** is the real bot and controller in the `fxa`
user's checkouts of `main`. **Dev** is the dev bot under `~fxa/dev`, a copy of a laptop's working
trees. Both use the same runners, proxy and store.

```mermaid
flowchart TD
  commit["Commit in a worktree"] --> ship["skills/fxa-ctl-dev/ship.sh"]
  ship --> push["rebase on origin/main, push main (both repos)"]
  push --> dev["vm.sh dev: copy both working trees to the dev bot"]
  dev --> try["test on the dev bot, or vm.sh dev smoke"]
  try --> promote["vm.sh promote"]
  promote --> same{"origin/main is exactly what dev ran?"}
  same -->|no| refuse["refuse"]
  same -->|yes| ci{"CI on both main commits"}
  ci -->|"red or still running"| refuse
  ci -->|green| sync["vm.sh sync: fast-forward the live checkouts, restart services"]
  ci -->|"no result"| tests["run the bot's tests here"] --> sync
  sync --> record["record old and new commits for rollback"]
  record --> check["deploy_check, then watch live for new errors"]
  check -->|"new error"| rollback["vm.sh rollback"]
  rollback --> back["reset both live checkouts to the recorded commits, restart"]
```

1. **Ship to dev.** `skills/fxa-ctl-dev/ship.sh` refuses a tree with uncommitted changes, rebases
   the controller tree and the bot tree on `origin/main`, pushes each one that has commits to `main`,
   and runs `vm.sh dev`. These repos take no PR (`skills/fxa-ctl-dev/SKILL.md`, "Commit and deploy").
2. **Dev.** `vm.sh dev` (`skills/fxa-manager/vm.sh`) sends both working trees, uncommitted files
   included, to the dev bot on the manager and restarts it. It records the tree IDs that it sent.
   The dev controller uses a fake Jira unless `FXA_DEV_REAL_JIRA=1`.
3. **Promote.** `vm.sh promote` deploys `main` to live. It refuses unless `origin/main` in both
   repos is exactly the tree that the last `vm.sh dev` sent (`promote_diff`). It reads CI for both
   commits (`promote_ci_wait`): red or still running refuses, green goes on, and no result runs the
   bot's tests locally (`promote_tests`).
4. **Sync.** `vm.sh sync` calls `infra/gce/manager.sh sync`. It fast-forwards both live checkouts
   under a lock and restarts the bot and the dashboard when they run. `vm.sh sync` by itself skips
   the promote checks.
5. **Record and check.** The promote writes the old and new commits to the deploy log on the
   manager (`deploy_record_script`), checks the services and the live commits (`deploy_check`),
   then watches the live error list for `FXA_PROMOTE_WATCH_S` seconds. A new open error fails the
   promote (`promote_watch`).
6. **Snapshot.** When the change touched a script that the Firecracker host runs, the promote
   starts `vm.sh fc refresh` (`promote_refresh_due`).
7. **Rollback.** `vm.sh rollback` moves both live checkouts back to the commits that the last
   promote replaced (`rollback_script`), restarts the bot and the dashboard, and checks them. `main`
   does not change: revert the commit there after. `fxa-secrets` is not rolled back.

What a deploy does not reach:

- A change to shared state (a `lib/db/` migration, the LLM proxy, the MCP gateway, secrets) reaches
  live data as soon as dev runs it (`skills/fxa-ctl-dev/SKILL.md`).
- A change under `packer/scripts/` reaches a GCE runner only through a new image
  (`fxa-sandbox-ctl --backend gce image build`). A Firecracker slot gets some scripts from its next
  snapshot refresh (`skills/fxa-ctl-dev/SKILL.md`, "Try a change before you deploy").
- A change to `infra/gce/manager-setup.sh` needs `bash infra/gce/manager.sh` (a reprovision).
  Not verified: which unit changes a plain sync also installs. Read the sync branch of
  `infra/gce/manager.sh`.

## 5. Secrets refresh

```mermaid
sequenceDiagram
  actor O as Operator
  participant V as vm.sh secret
  participant S as Secret Manager
  participant F as fxa-secrets on the manager
  participant U as Services

  O->>V: vm.sh secret fxa-name (hidden prompt)
  V->>S: add a version (create and grant on the first store)
  V->>F: run fxa-secrets as root
  F->>S: read every secret
  F->>F: all required secrets read? else change no file
  F->>U: write key files and .env files, owner fxa
  V->>U: restart the unit that reads the secret at start
```

1. **Store.** The operator runs `bash skills/fxa-manager/vm.sh secret fxa-<name>` in a real
   terminal. It reads the value at a hidden prompt, cleans it (`secret_clean`), and adds a version
   in Secret Manager. For a new secret it creates the secret and grants the manager's service
   account read access.
2. **Write.** It runs `/usr/local/sbin/fxa-secrets` on the manager (the installed copy of
   `infra/gce/fxa-secrets.sh`). The script reads every secret first. When a required secret cannot
   be read, it changes no file, so the services keep the last good files (`need`). An optional
   secret that does not exist reads as empty (`opt_get`).
3. **Files.** The script writes each file with its owner set before the move (`put`). The Anthropic
   API key goes only to `llm-proxy.env`. The upstream MCP tokens go only to `mcp-gateway.env`. The
   `.env` files are rebuilt from `ctl.env.base` and `bot.env.base`.
4. **Restart.** `vm.sh secret` restarts the unit that reads the secret once at start
   (`secret_unit`). For the LLM proxy it prints the restart command and does not run it, because a
   restart drops the model calls in flight.
5. **Boot.** `fxa-secrets.service` runs the same script at each boot of the manager
   (`infra/gce/manager-setup.sh`), so a reboot also picks up a rotated secret.

A team's own secret uses `profile secret-set <team> <secret>` with the value on stdin
(`teams_secret_set` in `lib/teams.sh`). The dashboard's team page calls the same command.

## 6. Team onboarding

A new team is a team record. A team can also have its own runner image.

```mermaid
flowchart TD
  rec["Write the record JSON"] --> create["profile create FILE (status draft)"]
  create --> val["team_record.py validate, live checks of the GitHub App and Jira"]
  val --> store["write teams/NAME.json to the bucket at generation 0"]
  store --> img{"profiles/NAME/image.sh exists?"}
  img -->|yes| build["image build --team NAME"]
  img -->|no| test
  build --> test["profile test NAME: boot one runner as the team"]
  test -->|failed| edit["profile set NAME FILE, then test again"]
  edit --> test
  test -->|passed| tested["write NAME.tested at this generation"]
  tested --> enable["profile enable NAME (status active)"]
  enable --> index["teams index changes"]
  index --> timer["teams-reconcile starts fxa-pass@NAME.timer when the team has a Jira queue"]
  enable --> slack["try it from Slack on the dev bot"]
```

1. **Record.** Write a JSON record. `PRODUCT.md`, section 5, lists the keys, and
   `lib/team_record.py` is the validator. `profile options` prints what the forms offer (cap
   ceilings, skills, boot scripts, connector names).
2. **Create.** `fxa-sandbox-ctl profile create <file>` (`teams_create` in `lib/teams.sh`). A new
   team starts as `draft`. The record is validated, checked live (`_teams_live`: the GitHub App on
   each work repo, the Jira project), stamped with the actor, and written to the bucket with a
   generation match, so a stale write fails (`_teams_write`). Each write adds an audit row
   (`_teams_audit`).
3. **Repo code (optional).** A team can have files in `profiles/<team>/`: `boot.sh`, `image.sh`,
   `test.sh`, `skills/`. These are repo code that a person reviews and ships with a deploy.
   A record names skills only from `skills/team-catalog.txt`.
4. **Image (optional).** With `profiles/<team>/image.sh`, run
   `fxa-sandbox-ctl --backend gce image build --team <team>`. It builds the family
   `fxa-dev-<team>` from the base image (`packer/team.pkr.hcl`, `vm_image_build` in
   `lib/vm-gce.sh`). `pipeline_load` then gives the team's runners that image, and such a team
   never uses a Firecracker slot (`_fc_owns`).
5. **Secrets (optional).** Store each secret that the record names with `profile secret-set`.
   `profile secrets <team>` shows which ones are present.
6. **Test.** `fxa-sandbox-ctl profile test <team>` (`teams_test`) boots one runner as the team,
   waits for the agent's first answer, runs a probe script in the runner (`_teams_probe_script`),
   and stops the runner. A pass writes the tested generation to `<team>.tested`.
7. **Enable.** `fxa-sandbox-ctl profile enable <team>` (`teams_status`). It refuses unless the
   team passed a test at its current generation. An active team keeps its test only for changes
   that a runner never reads; a change to a runner key needs draft, test and enable again
   (`teams_set`, `_teams_runner_keys`).
8. **Other hosts.** `profile sync` (`teams_sync`) makes a host's cache match the bucket and
   rebuilds `index.json`, which the bot and the dashboard read.
9. **Pipeline.** On the manager, a change of the index starts `infra/gce/teams-reconcile.sh`. It
   enables `fxa-pass@<team>.timer` for an active record team with a Jira queue, and disables the
   timer of a team that is off or gone.
10. **Verify.** Start a session for the team on the dev bot and read the start card: it must list
    each repo of the team. Then confirm that the runner uses the team's image
    (`skills/fxa-ctl-dev/SKILL.md`, "Try a change before you deploy").

The dashboard's team pages do the same steps through the controller (`dashboard/server.py`).
Not verified: which bot settings (`PROFILE_OPEN`, `PROFILE_USERS` in the bot's `.env`) a new team
also needs on live. `vm.sh promote` warns when a team is open on the dev bot but not on live
(`promote_access_drift`).
