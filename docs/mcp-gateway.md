# MCP gateway

How the gateway limits what a runner can read, and how to set it up.
[architecture.md](architecture.md) says where it sits in the system.

## What it enforces

Runners get no MCP server of their own and hold no GitHub, Jira, Slack or Figma
credential. `infra/mcp-gateway/gateway.py` runs on the manager beside the LLM
proxy and is the only holder of the upstream credential, a Runlayer Agent
Account token by default. A run asks for connectors; the runner then gets a
per-run token and one MCP server, `fxa`, with only those connectors' tools.

Every connector is read-only by construction:

- **`tools`** is an allowlist. A tool not on it does not exist for the runner.
- **`rules`** check or rewrite arguments before a call leaves: `equals` and
  `one_of` pin a value (`owner` must be `mozilla`), `set` forces one, `drop` removes one,
  `include` adds values to a list (`fields` always asks for `security` and `labels`; its
  `deny` refuses fields such as `issuelinks` that show other issues without their labels),
  and `jql_project` wraps a JQL search as `project = FXA AND level IS EMPTY AND (...)`,
  refusing JQL that would escape the group. Its `exclude_labels` also drops issues
  with those labels, such as `HackerOne` or `security` issues that have no security level.
- **`deny_result`** patterns withhold an answer before it reaches the runner,
  such as a Jira issue with a security level, or a `HackerOne` or `security` label. Jira returns
  `security` and `labels` only when `fields` asks for them, so keep the `include`
  rule with these patterns.
- **`redact`** [pattern, replacement] pairs rewrite the text of an answer, and
  the value of each key that **`redact_keys`** matches becomes `[redacted]`.
  The `sentry` connector uses them to remove emails, IPs, phone numbers,
  tokens, cookies and browser fingerprints, and reads only issues, events and
  traces. FxA uids and location stay: Slack readers debug with them.

GitHub is public, so `finish` refuses a PR whose title, body, commit message,
review-round text or added lines hold personal or internal data
(`lib/pii_guard.py`). In the added lines: an email at a mail provider such as
gmail.com, a public or private IP, a `+` phone number, a secret, or a GCE or
Kubernetes internal host name. In the PR text, also any email outside the test
and Mozilla domains, a phone number with separators, a uid, a token, a GCP
project or a Sentry user dump. Links are fine: internal ones are SSO-protected.
Test code may use fake uids, tokens and made-up domains. The checks are
patterns, so they can miss data in an unusual form. This holds for pipeline runs and Slack sessions. Check it
with `bash lib/finish-pii.check.sh`.

The upstream account's own permissions stay the real limit: give the Agent
Account read-only access, FXA only, and no security-level visibility.

A Slack channel on the `channel_id` allowlist can be private. Its text then
reaches every reader of the session thread, so allow only a channel whose
members can all start sessions. Figma screenshots come back inline, because
runners cannot reach the Figma image hosts.

## Set it up

1. Copy `infra/mcp-gateway/connectors.example.json` to
   `~/.config/fxa/mcp-gateway.json` and fill in the Runlayer URLs. Headers take
   `${VAR}` references, never literal credentials; `infra/gce/manager.sh` ships
   the file and refuses one that holds a credential.
2. Store the Agent Account token as the `fxa-runlayer-agent-token` secret. The
   secrets unit writes it to a file only the gateway reads.

   Without an Agent Account, use `Bearer ${RUNLAYER_OAUTH_TOKEN}` in the
   headers and run `bash infra/gce/manager.sh oauth`. You sign in to Runlayer
   in your browser, and the refresh token goes straight to the VM, where the
   gateway renews its access token. The gateway then acts as you and sees what
   you see, so its rules are the only limit. Run it again when renewal fails.
   Runlayer binds each sign-in to one URL, so each connector's proxy URL
   asks for its own. Do not use the plugin URL (`/mcp`): to this client it
   offers only `search_tools` and `execute_tool`, which the rules cannot check.

   The `sentry` connector goes straight to `mcp.sentry.dev`. Store a read-only
   Sentry user auth token as the `fxa-sentry-token` secret. The header scheme is
   `Sentry-Bearer`, because `Bearer` is only for Sentry's own OAuth tokens. The
   token belongs to one person, so Sentry stops when that person's token does.
   Its rules pin `organizationSlug` and `regionUrl`, and drop the `url` of
   `get_sentry_resource`: the server can send the token to the host those name.

   The `grafana` connector reads yardstick (Mozilla's Grafana) through two
   units on the manager: `fxa-grafana-iap` runs `mzcld` as a proxy that adds
   the IAP token (`manager.sh` builds `mzcld` with `gh` and Go: its repo is private), and `fxa-grafana-mcp` runs `mcp-grafana` with no write,
   admin or generic API tools. The gateway sends the Grafana service account
   token from the `fxa-grafana-token` secret, and its allowlist holds only
   read tools. For the IAP token, SRE must grant the manager's service account
   `roles/iam.serviceAccountOpenIdTokenCreator` on
   `grafana-iap-access@moz-fx-platform-mgmt-global.iam.gserviceaccount.com`.
   `mzcld` listens on every interface, so its unit drops port 3000 from all
   but loopback.
3. Run `bash infra/gce/firewall.sh plan`, then `apply`. It opens 8788 and 8789 from the runner subnets to the manager only, and ssh and 6080 to the `fxa-runner` tag only.
4. Pick connectors with the bot's `MCP_CONNECTORS`, which passes `task --mcp`.
   Slack sessions get the team's connectors. Pipeline runs, fix rounds and dependency
   fix runs get only `github-ci` and `circleci`, when the team's `mcp` list has them,
   on the team's work repos (`mcp_ci_only`). The
   pipeline's grounding pass on the host reads Figma and Bugzilla links instead.

Each call is a line in `~/.claude/state/mcp-gateway/calls.jsonl` with its run,
tool, outcome and time. A run is capped at `FXA_MCP_RUN_CAP_CALLS` calls (200).
Check it offline with `python3 infra/mcp-gateway/gateway_test.py` and
`bash lib/mcp-token.check.sh`.
