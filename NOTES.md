# The fxa-agent team CLI: notes of the build

Branch `improve/team-cli` in both repos. Nothing is merged, deployed or promoted. No real agent session ran: every test uses stubs, a fake server or an offline store.

## What works

- **M1, goals.** A goal is a routine run under a built-in `Goals` routine of the team, with the goal in `heads.goal`. The routine tick claims it and starts it with `task --source routine`. Code: `lib/goals.sh`, `lib/routine.py`, `lib/routines.sh`.
- **M1, endpoints.** `dashboard/server.py` has `GET /api/goals`, `GET /api/goals/<id>` (also `/events` and `/diff`), `POST /api/teams/<team>/goals`, and `POST /api/goals/<id>/<reply|interrupt|stop|resume|round|ready>`. Each one checks that the signed user is an admin of the goal's team. A check that cannot answer refuses.
- **M2, the CLI.** `cli/` is a Node 20 command with no dependencies: Google sign-in, `whoami`, teams, and the goal commands. `cli/README.md` has the setup and the exit codes.
- **M3, rounds.** After the PR opens, the tick follows it for 14 days. It starts a round for a comment of a team admin, a comment of a trusted reviewer, a conflict, and red CI, in that order. At a cap the goal says `needs-you`. The agent never merges and never approves.
- **M4, dashboard.** The team page has a Goals tab. All teams has a Goals column. The Teams badge and the team banner count the goals that need a person. Stats and the BigQuery export have the source `goal`.

## Commits

Controller (base `9bf497bb`):

| Commit | What |
|---|---|
| `e56b785b` | Run an admin's goal as a routine run, and follow its PR |
| `f17e07a2` | Goal endpoints for the admins of a team |
| `9a81650d` | Read a long conversation or diff without the argument limit |
| `50d1e160` | The `fxa-agent` CLI |
| `a732b45f` | A round counts only its own change, and the run carries its cost limit |
| `33e4fe88` | A merge or a close ends a goal that waits for a person |
| `5e2e1a9f` | Goals in the dashboard, Stats and the export, and private to admins |

This file is in the last commit. Bot (base `82cf98e`): `7424164`, run a goal as a routine run.

## Test results

| Check | Result |
|---|---|
| `bash skills/fxa-ctl-dev/test.sh changed` (macOS, at `5e2e1a9f`) | pass |
| `dashboard-v2`: typecheck, lint, build | pass |
| `dashboard-v2`: `npm test` | 326 pass |
| `dashboard-v2`: `npm run e2e` | 50 pass |
| Bot `npm test` | 304 pass |
| Bot `npm run e2e` | 174 of 174 pass, with 1 known failure that the suite already lists. In an earlier run with other jobs at the same time, `126-round-ceiling` timed out once. |
| `prove.sh` | Each new or changed check that I ran it on fails without its change: goals, goals-api, routines-cli, cli, private-reads, runs-recent, bq-export, stats. The new bot e2e fails with the old `src/app.js`. |

I did not run the Ubuntu half on this machine. It runs in CI after the push. Some checks also skip on macOS, because they need bash 4 or `/proc`.

I looked at the Goals tab with made-up goals: 1440 px light and 375 px dark. At 1024 px I checked only that the page does not scroll sideways.

## Try it on the dev bot

Do not use a goal that matters: a goal opens a real draft PR in the team's repo, and it costs money. `rounds` and `max_usd` below keep it small.

1. Deploy both trees to the dev bot:

   ```bash
   cd ~/Desktop/working2/fxa-sandbox-ctl-team-cli && FXA_DEV_BOT_ROOT=~/Desktop/working2/fxa-agent-bot-team-cli bash skills/fxa-manager/vm.sh dev
   ```

2. Check a goal and start nothing. Put your own address in `FXA_TEAM_ACTOR`:

   ```bash
   bash skills/fxa-manager/vm.sh dev fn - <<'EOF'
   export ROUTINES_ENV=dev FXA_TEAM_ACTOR=you@example.com
   echo '{"text": "Fix one typo in a README.", "until": "merged", "rounds": 1, "max_usd": 3}' > /tmp/goal.json
   cmd_goal create fxa /tmp/goal.json --dry-run
   EOF
   ```

3. Run the same command without `--dry-run`. It answers the goal with its ID, such as `g-12`. `ROUTINES_ENV=dev` is necessary: without it the goal is a live one, and the dev bot never takes it.
4. The dev bot's next tick claims it. Look at it with the command below, and with `vm.sh dev log`:

   ```bash
   bash skills/fxa-manager/vm.sh dev fn 'cmd_goal show g-12; cmd_goal events g-12'
   ```

5. When the PR is open, comment on it as a team admin. The next look at the PR is at most about 5 minutes later, and the state changes to `round`.
6. Stop it: `vm.sh dev fn 'export FXA_TEAM_ACTOR=you@example.com; cmd_goal stop g-12'`. Then close the PR by hand.

The dev bot shares the store with live. Until the promote, the live dashboard shows the `Goals` routine in that team's routine list, and counts it in the limit of 8 routines. Do not pause, edit or delete it there.

The CLI itself cannot reach the dev bot, because the dev deploy has no dashboard. `bash lib/cli.check.sh` runs the CLI against the real dashboard code, offline.

## What is not done

1. **M5, the sign-in through IAP (operator).** Create the desktop OAuth client, and add it to IAP's allowlist for programmatic access. Then run `fxa-agent config set server`, `config set client_id`, `fxa-agent login` and `fxa-agent whoami`. I tested the sign-in only against a fake Google, so this step is the largest unknown.
2. **A real run.** No goal ran on a runner. The dev bot steps above are the first one.
3. **M6.** `goal rounds-give`, `goal draft`, `goal rerun-ci`, shell completion, `docs/flows.md`, `PRODUCT.md`, and the eval of 3 goals.
4. The Overview page has no card that lists what needs you, so goals do not show there. They show in the Teams badge, All teams, the team banner and the Goals tab.
5. In Stats, the list of PRs still gives a goal's PR the source `slack`. The spend figures are correct.

## Decisions to confirm

Each open question of the plan has its recommended answer. I also decided these:

**How a goal runs**

1. The rounds start in the controller's tick (`goal_sweep`), not in the bot. The store then holds all of a goal's state, and a bot restart loses nothing.
2. A later turn queues the same run row again. One goal is one row, with one ID.
3. A round on a PR starts a new conversation at the head of the PR, so it includes each push made since.
4. `max_usd` limits each session, not the goal, and each round is a new session. The caps allow 2 review and CI rounds, 10 admin rounds and 5 rebases, so a goal can cost many times the limit. The cost shown is the sum. **Confirm this one first.**
5. A goal changes one repo. With `--no-pr` it can read more than one.
6. `--pr <link>` on a person's PR is the consent to push to that PR.
7. A CI round counts in the review limit. CI that fails outside the change gets one rerun for each head before an agent looks at it.
8. An interrupted goal that gets no reply goes idle. It ends as failed, or as needs-you when it has a PR. The work is saved.
9. An admin has at most 3 goals at work or queued (`GOALS_MOST`).

**The CLI and the API**

10. A goal of another team answers 404, not 403, so that the ID tells nothing.
11. `goal watch` polls JSON. There is no event stream.
12. Google can ask for the secret of a desktop client. The CLI reads it from stdin and saves it in its own config file, which only the user can read. PKCE protects the sign-in.

**The dashboard**

13. The `Goals` routine is not in the routine counts, and a person cannot edit, pause or run it there.
14. The words, the PR and the session of a goal are hidden from a viewer who is not a platform admin, in the views that all viewers share. Team admins use the Goals tab or the CLI.
15. The BigQuery export has no name of the person who asked.
16. The share of merged goals, the rounds and the cost for each goal are on the Goals tab, not in Stats.
17. The sixth source colour in the charts is the muted one, because the palette has five.
