#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "ollama>=0.4.0",
#   "pydantic>=2.0.0",
# ]
# ///
"""
ai_bridge.py — AI decision bridge for dependabot-automation

Uses a local Ollama instance for all inference — no external API calls,
no API key required.

Reads JSON context from stdin and writes a JSON result to stdout.
The generate-digest subcommand writes Markdown to stdout.

Subcommands:
  classify-risk        Risk-classify a dependency update before auto-merge.
  triage-failure       Classify a CI failure: retry / escalate / skip.
  classify-security    Detect whether a PR fixes a security vulnerability.
  generate-digest      Summarise the AUDIT_LOG_FILE as a Markdown digest.
                       Usage: generate-digest <path> [--since DAYS]

Environment:
  OLLAMA_HOST          Ollama base URL (default: http://localhost:11434)
  OLLAMA_MODEL         Override the default model (default: gemma4:e2b)
"""

import sys
import json
import argparse
import os
from datetime import datetime, timezone, timedelta
from typing import Literal

try:
    from pydantic import BaseModel
    import ollama
except ImportError:
    print(
        "ai_bridge: required packages missing — run: uv sync  (or: pip install ollama pydantic)",
        file=sys.stderr,
    )
    sys.exit(1)

# ---------------------------------------------------------------------------
# Client and model constants
# ---------------------------------------------------------------------------

DEFAULT_MODEL = os.environ.get("OLLAMA_MODEL", "gemma4:e2b")

# Build the client with an optional host override.
_ollama_host = os.environ.get("OLLAMA_HOST", "http://localhost:11434")
_client = ollama.Client(host=_ollama_host)


# ---------------------------------------------------------------------------
# Shared helper
# ---------------------------------------------------------------------------

def _structured_chat(prompt: str, schema: type[BaseModel]) -> BaseModel:
    """
    Ask Ollama to respond with a JSON object matching `schema`.
    Uses Ollama's native structured-output support (format=schema).
    """
    resp = _client.chat(
        model=DEFAULT_MODEL,
        messages=[{"role": "user", "content": prompt}],
        format=schema.model_json_schema(),
    )
    return schema.model_validate_json(resp.message.content)


def _plain_chat(prompt: str, max_tokens: int = 1024) -> str:
    """Free-form text response (used for digest generation)."""
    resp = _client.chat(
        model=DEFAULT_MODEL,
        messages=[{"role": "user", "content": prompt}],
        options={"num_predict": max_tokens},
    )
    return resp.message.content


# ---------------------------------------------------------------------------
# classify-risk
# ---------------------------------------------------------------------------

class RiskDecision(BaseModel):
    risk_level: Literal["low", "medium", "high"]
    should_auto_merge: bool
    reason: str


def _risk_prompt(ctx: dict) -> str:
    pr_body = (ctx.get("pr_body") or "").strip()
    changelog_section = pr_body[:4000] if pr_body else "(not available)"
    return f"""You are reviewing a Dependabot pull request for automatic merge safety.

PR title:    {ctx.get("pr_title", "(unknown)")}
Package:     {ctx.get("package", "(unknown)")}
Old version: {ctx.get("old_version", "(unknown)")}
New version: {ctx.get("new_version", "(unknown)")}

PR body / release notes (Dependabot-generated):
{changelog_section}

Classify the risk level and decide whether to auto-merge:
- low:    patch bump or changelog confirms backwards compatibility → should_auto_merge=true
- medium: minor bump, new APIs added but nothing removed → should_auto_merge=true
- high:   major bump, breaking changes mentioned, or changelog missing for major bump → should_auto_merge=false

Respond with a JSON object matching the required schema."""


def classify_risk(ctx: dict) -> dict:
    return _structured_chat(_risk_prompt(ctx), RiskDecision).model_dump()


# ---------------------------------------------------------------------------
# triage-failure
# ---------------------------------------------------------------------------

class TriageDecision(BaseModel):
    failure_type: Literal["flaky", "regression", "infrastructure"]
    recommendation: Literal["retry", "escalate", "skip"]
    reason: str


def _triage_prompt(ctx: dict) -> str:
    log_tail = (ctx.get("log_tail") or "").strip()
    log_section = log_tail[:5000] if log_tail else "(log unavailable)"
    return f"""You are triaging a CI failure on a Dependabot PR that has already been retried {ctx.get("retry_attempts", 0)} time(s).

Repository: {ctx.get("repo", "(unknown)")}
PR title:   {ctx.get("pr_title", "(unknown)")}

Failing step output (last 100 lines):
{log_section}

Classify the failure and recommend an action:

failure_type:
- flaky        — non-deterministic failure unrelated to the dependency change
- regression   — the dependency update broke something in the codebase
- infrastructure — environmental problem (OOM, disk, registry, runner)

recommendation:
- retry        — trigger one more workflow run (for flaky)
- escalate     — post a comment on the PR (for regression)
- skip         — leave the PR alone, next run will retry (for infrastructure)

Respond with a JSON object matching the required schema."""


def triage_failure(ctx: dict) -> dict:
    return _structured_chat(_triage_prompt(ctx), TriageDecision).model_dump()


# ---------------------------------------------------------------------------
# classify-security
# ---------------------------------------------------------------------------

class SecurityDecision(BaseModel):
    is_security_fix: bool
    severity: Literal["critical", "high", "medium", "low", "none"]
    cve_ids: list[str]
    summary: str


def _security_prompt(ctx: dict) -> str:
    body = (ctx.get("pr_body") or "").strip()
    return f"""Analyse this Dependabot PR to determine if it fixes a security vulnerability.

PR title: {ctx.get("pr_title", "")}

PR body:
{body[:3000]}

Extract any CVE IDs (CVE-YYYY-NNNNN) or GitHub Security Advisory IDs (GHSA-xxxx-xxxx-xxxx).
Set is_security_fix=true if the update addresses a known vulnerability.
Set severity to critical/high/medium/low based on the advisory, or "none" if not a security fix.
Set summary to a one-sentence plain-English description, or an empty string.

Respond with a JSON object matching the required schema."""


def classify_security(ctx: dict) -> dict:
    return _structured_chat(_security_prompt(ctx), SecurityDecision).model_dump()


# ---------------------------------------------------------------------------
# generate-digest
# ---------------------------------------------------------------------------

def generate_digest(audit_log_path: str, since_days: int = 7) -> str:
    cutoff = datetime.now(timezone.utc) - timedelta(days=since_days)
    entries: list[dict] = []

    try:
        with open(audit_log_path) as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    entry = json.loads(line)
                    ts_str = entry.get("timestamp", "")
                    ts = datetime.fromisoformat(ts_str.replace("Z", "+00:00"))
                    if ts >= cutoff:
                        entries.append(entry)
                except (json.JSONDecodeError, ValueError):
                    continue
    except FileNotFoundError:
        return f"Audit log not found: {audit_log_path}"

    if not entries:
        return f"No audit entries found in the last {since_days} days."

    by_outcome: dict[str, int] = {}
    by_repo: dict[str, dict[str, int]] = {}

    for e in entries:
        outcome = e.get("outcome", "unknown")
        repo    = e.get("repo", "unknown")
        by_outcome[outcome] = by_outcome.get(outcome, 0) + 1
        if repo not in by_repo:
            by_repo[repo] = {}
        by_repo[repo][outcome] = by_repo[repo].get(outcome, 0) + 1

    total = sum(by_outcome.values())
    outcome_lines = "\n".join(f"  {k}: {v}" for k, v in sorted(by_outcome.items()))
    repo_lines = "\n".join(
        f"  {repo}: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items()))
        for repo, counts in sorted(by_repo.items())
    )

    prompt = f"""Generate a concise Markdown digest of Dependabot automation activity.

Period: last {since_days} days
Total PRs processed: {total}

Outcome breakdown:
{outcome_lines}

Per-repository breakdown:
{repo_lines}

Write a Markdown report (under 350 words) with these sections:
1. A one-line headline summarising the period
2. **What went well** — highlight successful repos/merges
3. **Needs attention** — repos with failures or repeated issues
4. **Next steps** — one or two actionable suggestions

Use plain GitHub-flavoured Markdown. No HTML."""

    return _plain_chat(prompt, max_tokens=1024)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

USAGE = """\
Usage: ai_bridge.py <subcommand> [args]

Subcommands:
  classify-risk        Read JSON from stdin, write risk JSON to stdout
  triage-failure       Read JSON from stdin, write triage JSON to stdout
  classify-security    Read JSON from stdin, write security JSON to stdout
  generate-digest <path> [--since DAYS]   Write Markdown digest to stdout

Environment:
  OLLAMA_HOST   Ollama base URL (default: http://localhost:11434)
  OLLAMA_MODEL  Model to use     (default: gemma4:e2b)
"""


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit(USAGE)

    cmd = sys.argv[1]

    try:
        if cmd == "classify-risk":
            ctx = json.load(sys.stdin)
            print(json.dumps(classify_risk(ctx)))

        elif cmd == "triage-failure":
            ctx = json.load(sys.stdin)
            print(json.dumps(triage_failure(ctx)))

        elif cmd == "classify-security":
            ctx = json.load(sys.stdin)
            print(json.dumps(classify_security(ctx)))

        elif cmd == "generate-digest":
            parser = argparse.ArgumentParser(prog="ai_bridge.py generate-digest")
            parser.add_argument("audit_log", help="Path to the JSONL audit log file")
            parser.add_argument("--since", type=int, default=7, metavar="DAYS",
                                help="Include entries from the last N days (default: 7)")
            args = parser.parse_args(sys.argv[2:])
            print(generate_digest(args.audit_log, args.since))

        else:
            sys.exit(f"Unknown subcommand: {cmd!r}\n\n{USAGE}")

    except ollama.ResponseError as exc:
        # Model not found is the most common startup error
        if "not found" in str(exc).lower():
            print(
                f"ai_bridge: model '{DEFAULT_MODEL}' not found — run: ollama pull {DEFAULT_MODEL}",
                file=sys.stderr,
            )
        else:
            print(f"ai_bridge: Ollama error — {exc}", file=sys.stderr)
        sys.exit(1)
    except (ConnectionError, OSError) as exc:
        print(
            f"ai_bridge: cannot reach Ollama at {_ollama_host} — is 'ollama serve' running? ({exc})",
            file=sys.stderr,
        )
        sys.exit(1)
    except Exception as exc:  # noqa: BLE001
        print(f"ai_bridge: unexpected error — {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
