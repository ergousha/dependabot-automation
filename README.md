# Dependabot Automation

## Purpose

Managing Dependabot pull requests across many repositories is tedious: PRs go stale, checks fail intermittently, and merging requires constant human attention. This tool automates the full lifecycle of dependency-update PRs so that low-risk bot PRs are handled without any manual intervention.

It runs as a cron job or systemd timer, picks up eligible bot PRs across all configured repositories, rebases stale branches, waits for CI checks to complete, retries failed GitHub Actions workflows, optionally approves PRs blocked by review policies, and finally merges them — all non-interactively.

## Files

- `dependabot-automation.conf` — repository list and policy settings
- `dependabot-automation.sh` — the automation script

## What it does

On each run the script executes the following steps:

1. Validates the config file and repository URLs.
2. Scans open PRs in each repository and selects those authored by allowed bot accounts.
3. Picks at most one PR per repository, up to `MAX_OPEN_PRS_PER_RUN` total.
4. Processes PRs from different repositories in parallel; only one PR per repository runs at a time.
5. For each selected PR, inspects its mergeability state.
6. If the branch is behind its base branch, rebases it locally and force-pushes it back.
7. Polls GitHub Actions workflow runs and other status checks until all reach a terminal state.
8. Reruns only GitHub Actions-sourced failures, up to the configured retry limit.
9. If a PR is blocked by review requirements and `AUTO_APPROVE=true`, approves it using the active `gh` session.
10. Merges the PR once all checks pass and the repository merge policy allows it.

During the PR listing phase the script logs per repository:

- total number of open PRs
- number of eligible bot PRs

## Configuration

See `dependabot-automation.conf.example` for a fully annotated template.

| Setting | Default | Description |
|---|---|---|
| `REPOSITORIES` | *(required)* | Bash array of `https://github.com/owner/repo` URLs to monitor. |
| `ALLOWED_BOT_USERS` | *(required)* | Bash array of GitHub logins that may trigger automation. Accepts plain logins as well as `app/<name>` or `<name>[bot]` forms. |
| `MAX_OPEN_PRS_PER_RUN` | *(required)* | Maximum number of PRs to process in a single run. Each repository contributes at most one PR; this setting caps the total. |
| `MAX_FAILED_CHECK_RERUNS` | *(required)* | How many times a failed GitHub Actions workflow may be retried before the PR is abandoned. |
| `AUTO_APPROVE` | *(required)* | `true` or `false`. When `true`, approves a PR that is blocked solely by review requirements. |
| `AUTO_MERGE` | *(required)* | `true` or `false`. When `true`, merges the PR once it is ready. |
| `MERGE_STRATEGY` | *(required)* | Preferred merge method: `rebase`, `squash`, or `merge`. Falls back to a supported method if the repository does not allow the configured one. |
| `AUDIT_LOG_FILE` | *(disabled)* | Path to a JSONL file where each processed PR is appended as a structured record. Each line contains `timestamp`, `run_id`, `repo`, `pr`, `author`, `outcome` (`success`/`failed`/`lock_skipped`), and `duration_seconds`. Leave unset to disable. |
| `APPROVE_COMMENT` | `"Automatically approved by dependabot-automation"` | Review body posted when `AUTO_APPROVE=true` triggers an automatic approval. |
| `ACTIVE_CHECK_POLL_SECONDS` | `30` | How often (in seconds) to re-poll checks while they are still running or pending. |
| `POST_RERUN_POLL_SECONDS` | `15` | How long to wait after triggering a failed-workflow rerun before polling again. |

## Running

```bash
chmod +x ./dependabot-automation.sh
./dependabot-automation.sh
```

To use a custom config file:

```bash
DEPENDABOT_AUTOMATION_CONFIG=/path/to/custom.conf ./dependabot-automation.sh
```

## Requirements

- [`gh`](https://cli.github.com/) — GitHub CLI, authenticated with a token that has `repo` and `workflow` scopes
- `git`
- `jq`

## Troubleshooting

If `gh` commands cannot reach the GitHub API, the script writes additional troubleshooting lines to stderr. Transient network errors trigger up to three automatic retries with a five-second delay between attempts.

Things to check when you see *connection refused* or *could not resolve host*:

- Outbound access to `api.github.com:443` from this host
- Firewall, proxy, VPN, or corporate egress rules that might block GitHub
- `gh auth status` — confirms the active session and token scopes
- `curl -I https://api.github.com` — confirms basic HTTPS connectivity

## Cron example

```cron
*/15 * * * * cd /opt/dependabot-automation && /opt/dependabot-automation/dependabot-automation.sh >> /var/log/dependabot-automation.log 2>&1
```

## systemd example

`/etc/systemd/system/dependabot-automation.service`

```ini
[Unit]
Description=Dependabot PR automation
After=network-online.target

[Service]
Type=oneshot
WorkingDirectory=/opt/dependabot-automation
ExecStart=/opt/dependabot-automation/dependabot-automation.sh
```

`/etc/systemd/system/dependabot-automation.timer`

```ini
[Unit]
Description=Run Dependabot PR automation periodically

[Timer]
OnBootSec=5m
OnUnitActiveSec=15m
Unit=dependabot-automation.service

[Install]
WantedBy=timers.target
```

Enable and start:

```bash
systemctl daemon-reload
systemctl enable --now dependabot-automation.timer
```
