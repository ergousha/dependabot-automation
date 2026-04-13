# Dependabot Automation

## Purpose

Managing Dependabot pull requests across many repositories is tedious: PRs go stale, checks fail intermittently, and merging requires constant human attention. This tool automates the full lifecycle of dependency-update PRs so that low-risk bot PRs are handled without any manual intervention.

It runs as a cron job or systemd timer, picks up eligible bot PRs across all configured repositories, rebases stale branches, waits for CI checks to complete, retries failed GitHub Actions workflows, optionally approves PRs blocked by review policies, and finally merges them — all non-interactively.

With `AI_ENABLED=true` the tool gains three AI-powered decision layers driven by a local [Ollama](https://ollama.com) instance: risk classification before every merge, intelligent CI failure triage when the retry limit is reached, and automatic security PR prioritisation — so that vulnerabilities are patched first and breaking changes are never merged silently. All inference runs locally; no API key or internet access is required.

## Files

| File | Purpose |
|---|---|
| `dependabot-automation.sh` | Main automation script |
| `dependabot-automation.conf` | Active configuration (gitignored) |
| `dependabot-automation.conf.example` | Annotated configuration template |
| `ai_bridge.py` | Python bridge to the Anthropic API (optional) |
| `requirements.txt` | Python dependencies for the AI bridge |

## What it does

On each run the script executes the following steps:

1. Validates the config file and repository URLs.
2. Scans open PRs in each repository and selects those authored by allowed bot accounts.
3. Detects security PRs (CVE IDs, GHSA IDs, advisory keywords) and sorts them to the front of the queue.
4. Picks at most one PR per repository, up to `MAX_OPEN_PRS_PER_RUN` total.
5. Processes PRs from different repositories in parallel; only one PR per repository runs at a time.
6. For each selected PR, inspects its mergeability state.
7. If the branch is behind or diverged from its base branch, rebases it locally and force-pushes it back before inspecting or rerunning any checks.
8. Polls GitHub Actions workflow runs and other status checks until all reach a terminal state.
9. Reruns only GitHub Actions-sourced failures, up to the configured retry limit.
10. If a PR is blocked by review requirements and `AUTO_APPROVE=true`, approves it using the active `gh` session only when no active approval already exists.
11. **[AI]** If `AI_ENABLED=true`, classifies the update risk before merging; high-risk PRs are skipped and a comment is posted explaining why.
12. Merges the PR once all checks pass and the repository merge policy allows it.
13. Appends a structured JSONL record to `AUDIT_LOG_FILE` if configured.

During the PR listing phase the script logs per repository:

- total number of open PRs
- number of eligible bot PRs
- number of PRs dropped by the one-per-repository limit
- number of PRs dropped by the `MAX_OPEN_PRS_PER_RUN` cap

## AI features

All AI features are **opt-in** and require `AI_ENABLED=true` in the configuration. The script operates identically to its non-AI behaviour when `AI_ENABLED=false` (the default).

### 1 — Risk classification before auto-merge

Before every merge, Claude reads the PR title and the Dependabot-generated release notes (already present in the PR body) and classifies the update as `low`, `medium`, or `high` risk.

| Risk | Behaviour |
|---|---|
| `low` | Merge proceeds as normal |
| `medium` | Merge proceeds; risk level logged |
| `high` | Merge is skipped; a comment is posted on the PR explaining the decision |

Typical triggers for `high` risk: major version bumps (`v1 → v2`), explicit breaking-change notices in the changelog, or a missing changelog for a major bump.

**Model**: `gemma4:e2b` (local via Ollama).

### 2 — CI failure triage

When a GitHub Actions workflow fails and the configured retry limit (`MAX_FAILED_CHECK_RERUNS`) is reached, the model reads the last 100 lines of the failing step log and classifies the failure:

| Classification | Action |
|---|---|
| `flaky` | One additional retry is authorised |
| `infrastructure` | PR is skipped silently; next scheduled run retries |
| `regression` | A comment is posted on the PR; the run is abandoned |

This prevents wasting CI minutes on environmental failures and surfaces real regressions faster.

**Model**: `gemma4:e2b` (local via Ollama).

### 3 — Security PR prioritisation

During the listing phase, PR titles and bodies are scanned for CVE IDs (`CVE-YYYY-NNNNN`), GitHub Security Advisory IDs (`GHSA-xxxx`), and security-related keywords. Matching PRs are sorted to the front of the processing queue so that vulnerability fixes are never delayed behind routine bumps.

This detection uses fast regex — no API call, no added cost or latency.

### Digest generation

The `ai_bridge.py generate-digest` subcommand reads the `AUDIT_LOG_FILE` and produces a Markdown summary of recent activity. Run it manually or from a cron job to generate weekly reports:

```bash
python3 ai_bridge.py generate-digest /var/log/dependabot-automation-audit.jsonl --since 7
```

### AI setup

Install `uv` and `ollama` if you don't have them:

```bash
brew install uv ollama
```

Pull the model and start the Ollama server:

```bash
ollama pull gemma4:e2b
ollama serve          # or: brew services start ollama
```

Enable AI in the config:

```bash
# dependabot-automation.conf
AI_ENABLED=true
```

`uv` manages Python and the `ollama`/`pydantic` packages automatically on the first run — no manual virtualenv or `pip install` needed. The script checks that `uv` is in `PATH` and that Ollama is reachable before touching any repository. All inference is local; no API key is required.

To use a different model or a remote Ollama instance, set these variables before running the script:

```bash
export OLLAMA_HOST="http://my-ollama-host:11434"
export OLLAMA_MODEL="llama3.2:1b"
```

You can also run `ai_bridge.py` standalone without the main script:

```bash
./ai_bridge.py generate-digest /var/log/dependabot-automation-audit.jsonl --since 7
```

Or sync the project environment explicitly:

```bash
uv sync
```

## Configuration

See `dependabot-automation.conf.example` for a fully annotated template.

### Core settings

| Setting | Default | Description |
|---|---|---|
| `REPOSITORIES` | *(required)* | Bash array of `https://github.com/owner/repo` URLs to monitor. |
| `ALLOWED_BOT_USERS` | *(required)* | Bash array of GitHub logins that may trigger automation. Accepts plain logins as well as `app/<name>` or `<name>[bot]` forms. |
| `MAX_OPEN_PRS_PER_RUN` | *(required)* | Maximum number of PRs to process in a single run. Each repository contributes at most one PR; this setting caps the total. |
| `MAX_FAILED_CHECK_RERUNS` | *(required)* | How many times a failed GitHub Actions workflow may be retried before the PR is abandoned (or handed to AI triage). |
| `AUTO_APPROVE` | *(required)* | `true` or `false`. When `true`, approves a PR that is blocked solely by review requirements, but only if the PR does not already have an active approval. |
| `AUTO_MERGE` | *(required)* | `true` or `false`. When `true`, merges the PR once it is ready. |
| `MERGE_STRATEGY` | *(required)* | Preferred merge method: `rebase`, `squash`, or `merge`. Falls back to a supported method if the repository does not allow the configured one. |

### AI settings

| Setting | Default | Description |
|---|---|---|
| `AI_ENABLED` | `false` | Master switch for all AI features. Requires `python3`, `anthropic` package, and `ANTHROPIC_API_KEY`. |
| `AI_BRIDGE_SCRIPT` | `./ai_bridge.py` | Path to `ai_bridge.py`. Override if installed to a shared location. |
| `AI_RISK_CLASSIFY` | `true` | Classify risk before each auto-merge when `AI_ENABLED=true`. |
| `AI_FAILURE_TRIAGE` | `true` | Triage CI failures at the retry limit when `AI_ENABLED=true`. |

### Optional settings

| Setting | Default | Description |
|---|---|---|
| `AUDIT_LOG_FILE` | *(disabled)* | Path to a JSONL file where each processed PR is appended. Each line: `timestamp`, `run_id`, `repo`, `pr`, `author`, `outcome` (`success`/`failed`/`lock_skipped`), `duration_seconds`. |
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

### Always required

- [`gh`](https://cli.github.com/) — GitHub CLI, authenticated with a token that has `repo` and `workflow` scopes
- `git`
- `jq`

### Required when `AI_ENABLED=true`

- [`uv`](https://docs.astral.sh/uv/) (`brew install uv`) — manages Python and packages automatically
- [`ollama`](https://ollama.com) running locally (`brew install ollama && ollama serve`)
- Model pulled: `ollama pull gemma4:e2b`

## Troubleshooting

If `gh` commands cannot reach the GitHub API, the script writes additional troubleshooting lines to stderr. Transient network errors trigger up to three automatic retries with a five-second delay between attempts. GitHub API rate-limit responses trigger a 60-second back-off before retrying.

Things to check when you see *connection refused* or *could not resolve host*:

- Outbound access to `api.github.com:443` from this host
- Firewall, proxy, VPN, or corporate egress rules that might block GitHub
- `gh auth status` — confirms the active session and token scopes
- `curl -I https://api.github.com` — confirms basic HTTPS connectivity

## Cron example

```cron
*/15 * * * * cd /opt/dependabot-automation && /opt/dependabot-automation/dependabot-automation.sh >> /var/log/dependabot-automation.log 2>&1
```

Optional weekly digest (requires `AI_ENABLED=true` and `AUDIT_LOG_FILE` configured):

```cron
0 9 * * 1 python3 /opt/dependabot-automation/ai_bridge.py generate-digest /var/log/dependabot-automation-audit.jsonl --since 7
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
