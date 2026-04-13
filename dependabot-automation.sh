#!/usr/bin/env bash

set -Eeuo pipefail
IFS=$'\n\t'

export GH_PAGER=cat
export GIT_TERMINAL_PROMPT=0

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${DEPENDABOT_AUTOMATION_CONFIG:-$SCRIPT_DIR/dependabot-automation.conf}"
MAIN_BASHPID="$BASHPID"
WORK_ROOT=""
GH_RETRY_ATTEMPTS=3
GH_RETRY_DELAY_SECONDS=5
ACTIVE_CHECK_POLL_SECONDS=30
POST_RERUN_POLL_SECONDS=15
RATE_LIMIT_RETRY_SECONDS=60
APPROVE_COMMENT="Thank you bot! This PR looks good to me and is approved for merging."
RUN_ID=""
AI_BRIDGE_SCRIPT="${SCRIPT_DIR}/ai_bridge.py"

log() {
  local level="$1"
  shift
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$level" "$*" >&2
}

die() {
  log ERROR "$*"
  exit 1
}

cleanup() {
  if [[ "$BASHPID" != "$MAIN_BASHPID" ]]; then
    return
  fi

  if [[ -n "$WORK_ROOT" && -d "$WORK_ROOT" ]]; then
    rm -rf -- "$WORK_ROOT"
  fi
}

on_error() {
  local exit_code="$1"
  local line_no="$2"
  log ERROR "Unexpected failure at line $line_no with exit code $exit_code"
  exit "$exit_code"
}

trap cleanup EXIT
trap 'on_error $? $LINENO' ERR

require_command() {
  local command_name="$1"
  command -v "$command_name" >/dev/null 2>&1 || die "Required command not found: $command_name"
}

is_positive_integer() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

normalize_repo_url() {
  local repo_url="$1"
  if [[ ! "$repo_url" =~ ^https://github\.com/[^/]+/[^/]+/?$ ]]; then
    die "Invalid GitHub repository URL: $repo_url"
  fi

  repo_url="${repo_url#https://github.com/}"
  repo_url="${repo_url%/}"
  printf '%s\n' "$repo_url"
}

contains_value() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

normalize_login() {
  local login="$1"
  login="${login#app/}"
  login="${login%"[bot]"}"
  printf '%s\n' "$login"
}

is_allowed_bot_login() {
  local login normalized_login
  login="$1"
  normalized_login="$(normalize_login "$login")"

  contains_value "$login" "${ALLOWED_BOT_USERS[@]}" || contains_value "$normalized_login" "${ALLOWED_BOT_USERS[@]}"
}

load_config() {
  [[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"

  declare -p REPOSITORIES >/dev/null 2>&1 || die "REPOSITORIES must be defined as a Bash array"
  declare -p ALLOWED_BOT_USERS >/dev/null 2>&1 || die "ALLOWED_BOT_USERS must be defined as a Bash array"

  (( ${#REPOSITORIES[@]} > 0 )) || die "REPOSITORIES must contain at least one GitHub repository URL"
  (( ${#ALLOWED_BOT_USERS[@]} > 0 )) || die "ALLOWED_BOT_USERS must contain at least one login"

  is_positive_integer "${MAX_FAILED_CHECK_RERUNS:-}" || die "MAX_FAILED_CHECK_RERUNS must be a positive integer"
  is_positive_integer "${MAX_OPEN_PRS_PER_RUN:-}" || die "MAX_OPEN_PRS_PER_RUN must be a positive integer"

  if [[ -n "${ACTIVE_CHECK_POLL_SECONDS:-}" ]]; then
    is_positive_integer "$ACTIVE_CHECK_POLL_SECONDS" || die "ACTIVE_CHECK_POLL_SECONDS must be a positive integer"
  fi

  if [[ -n "${POST_RERUN_POLL_SECONDS:-}" ]]; then
    is_positive_integer "$POST_RERUN_POLL_SECONDS" || die "POST_RERUN_POLL_SECONDS must be a positive integer"
  fi

  if [[ -n "${AUDIT_LOG_FILE:-}" ]]; then
    touch "$AUDIT_LOG_FILE" 2>/dev/null || die "Cannot write to AUDIT_LOG_FILE: $AUDIT_LOG_FILE"
  fi

  case "${AI_ENABLED:-false}" in
    true|false) ;;
    *) die "AI_ENABLED must be true or false" ;;
  esac

  if [[ "${AI_ENABLED:-false}" == "true" ]]; then
    [[ -f "$AI_BRIDGE_SCRIPT" ]] \
      || die "AI_ENABLED=true but AI bridge not found: $AI_BRIDGE_SCRIPT (set AI_BRIDGE_SCRIPT to override)"
    command -v uv >/dev/null 2>&1 \
      || die "AI_ENABLED=true but uv not found in PATH — install with: brew install uv"
    local ollama_host="${OLLAMA_HOST:-http://localhost:11434}"
    curl -sf --max-time 3 "$ollama_host/api/version" >/dev/null 2>&1 \
      || die "AI_ENABLED=true but Ollama is not reachable at $ollama_host — run: ollama serve"
  fi

  case "${AUTO_APPROVE:-}" in
    true|false) ;;
    *) die "AUTO_APPROVE must be true or false" ;;
  esac

  case "${AUTO_MERGE:-}" in
    true|false) ;;
    *) die "AUTO_MERGE must be true or false" ;;
  esac

  case "${MERGE_STRATEGY:-}" in
    merge|rebase|squash) ;;
    *) die "MERGE_STRATEGY must be one of: merge, rebase, squash" ;;
  esac

}

verify_repository_access() {
  local repo="$1"
  run_gh gh repo view "$repo" --json nameWithOwner >/dev/null
}

format_command() {
  local arg command_text=""

  for arg in "$@"; do
    if [[ -n "$command_text" ]]; then
      command_text+=" "
    fi
    command_text+="$arg"
  done

  printf '%s\n' "$command_text"
}

is_transient_github_cli_error() {
  local error_output="$1"
  local error_text
  error_text="${error_output,,}"

  [[ "$error_text" == *"connect: connection refused"* \
    || "$error_text" == *"dial tcp"* \
    || "$error_text" == *"tls handshake timeout"* \
    || "$error_text" == *"i/o timeout"* \
    || "$error_text" == *"could not resolve host"* \
    || "$error_text" == *"no such host"* ]]
}

is_rate_limit_error() {
  local error_text="${1,,}"
  [[ "$error_text" == *"api rate limit exceeded"* \
    || "$error_text" == *"rate limit exceeded"* \
    || "$error_text" == *"secondary rate limit"* ]]
}

log_github_cli_troubleshooting() {
  local error_output="$1"
  local error_text
  error_text="${error_output,,}"

  if [[ "$error_text" == *"connect: connection refused"* || "$error_text" == *"dial tcp"* ]]; then
    log ERROR "Troubleshooting: verify outbound access to api.github.com:443 from this host"
    log ERROR "Troubleshooting: check firewall, proxy, VPN, or corporate network rules blocking GitHub"
    log ERROR "Troubleshooting: run 'gh auth status' and 'curl -I https://api.github.com' from this machine"
    log ERROR "Troubleshooting: retry later if the network path or GitHub endpoint is temporarily unavailable"
    return
  fi

  if [[ "$error_text" == *"could not resolve host"* || "$error_text" == *"no such host"* ]]; then
    log ERROR "Troubleshooting: verify DNS resolution for api.github.com on this host"
    log ERROR "Troubleshooting: run 'getent hosts api.github.com' or 'nslookup api.github.com'"
    return
  fi

  if [[ "$error_text" == *"tls handshake timeout"* || "$error_text" == *"i/o timeout"* ]]; then
    log ERROR "Troubleshooting: network connectivity to GitHub is timing out; check proxy, VPN, and egress latency"
    log ERROR "Troubleshooting: retry the command and confirm 'curl -I https://api.github.com' completes successfully"
    return
  fi

  if [[ "$error_text" == *"authentication failed"* || "$error_text" == *"requires authentication"* || "$error_text" == *"http 401"* || "$error_text" == *"http 403"* ]]; then
    log ERROR "Troubleshooting: confirm the GitHub CLI session and token scopes with 'gh auth status'"
    log ERROR "Troubleshooting: re-authenticate with 'gh auth login' if the token is missing or expired"
  fi
}

run_gh() {
  local output exit_code attempt=1
  local command_text
  command_text="$(format_command "$@")"

  while true; do
    set +e
    output="$("$@" 2>&1)"
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 0 ]]; then
      printf '%s\n' "$output"
      return 0
    fi

    if (( attempt < GH_RETRY_ATTEMPTS )) && is_rate_limit_error "$output"; then
      log WARN "GitHub API rate limit hit (attempt $attempt/$GH_RETRY_ATTEMPTS): $command_text"
      log WARN "Sleeping ${RATE_LIMIT_RETRY_SECONDS}s before retry"
      attempt=$((attempt + 1))
      sleep "$RATE_LIMIT_RETRY_SECONDS"
      continue
    fi

    if (( attempt < GH_RETRY_ATTEMPTS )) && is_transient_github_cli_error "$output"; then
      log WARN "GitHub CLI command failed (attempt $attempt/$GH_RETRY_ATTEMPTS): $command_text"
      printf '%s\n' "$output" >&2
      log WARN "Retrying in $GH_RETRY_DELAY_SECONDS second(s) after transient GitHub network error"
      attempt=$((attempt + 1))
      sleep "$GH_RETRY_DELAY_SECONDS"
      continue
    fi

    log ERROR "GitHub CLI command failed: $command_text"
    printf '%s\n' "$output" >&2
    log_github_cli_troubleshooting "$output"
    return "$exit_code"
  done
}

build_allowed_bots_json() {
  printf '%s\n' "${ALLOWED_BOT_USERS[@]}" | jq -R . | jq -s .
}

repo_lock_dir() {
  local repo="$1"
  printf '%s/.repo-lock-%s\n' "$WORK_ROOT" "${repo//\//-}"
}

acquire_repo_lock() {
  local repo="$1"
  local lock_dir
  lock_dir="$(repo_lock_dir "$repo")"

  mkdir "$lock_dir" 2>/dev/null
}

release_repo_lock() {
  local repo="$1"
  local lock_dir
  lock_dir="$(repo_lock_dir "$repo")"

  rm -rf -- "$lock_dir"
}

_write_audit_entry() {
  [[ -z "${AUDIT_LOG_FILE:-}" ]] && return 0
  local repo="$1" pr_number="$2" author="$3" outcome="$4" duration_seconds="$5"
  # Append is atomic for lines well under PIPE_BUF; safe for concurrent subshells.
  printf '{"timestamp":"%s","run_id":"%s","repo":"%s","pr":%s,"author":"%s","outcome":"%s","duration_seconds":%s}\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$RUN_ID" "$repo" "$pr_number" "$author" "$outcome" "$duration_seconds" \
    >> "$AUDIT_LOG_FILE"
}

run_ai_bridge() {
  local subcommand="$1"
  shift
  uv run "$AI_BRIDGE_SCRIPT" "$subcommand" "$@"
}

# Build risk-classification context from the current PR JSON and pipe it into
# the bridge.  Returns JSON: {risk_level, should_auto_merge, reason}.
classify_pr_risk() {
  local repo="$1"
  local pr_json="$2"

  jq -cn \
    --arg repo "$repo" \
    --argjson pr "$pr_json" \
    '{
      repo:        $repo,
      pr_title:    $pr.title,
      pr_body:     (($pr.body // "")[:4000]),
      package:     (($pr.title | capture("Bump (?<p>[^ ]+) from")?) // {p:""} | .p),
      old_version: (($pr.title | capture("from (?<v>[^ ]+) to")?)   // {v:""} | .v),
      new_version: (($pr.title | capture(" to (?<v>[^ ]+)")?)        // {v:""} | .v)
    }' \
  | run_ai_bridge classify-risk
}

# Fetch the last 100 lines of the first failed workflow log and pipe them into
# the bridge.  Returns JSON: {failure_type, recommendation, reason}.
triage_pr_ci_failure() {
  local repo="$1"
  local pr_number="$2"
  local pr_title="$3"
  local retry_attempts="$4"
  local workflow_runs_json="$5"

  local first_failed_run_id log_tail=""
  first_failed_run_id="$(jq -r '
    .workflow_runs[]
    | select(.status == "completed")
    | select(.conclusion | IN("failure","timed_out","action_required","cancelled","startup_failure","stale"))
    | .id
  ' <<<"$workflow_runs_json" | head -1)"

  if [[ -n "$first_failed_run_id" ]]; then
    log_tail="$(run_gh gh run view "$first_failed_run_id" --repo "$repo" --log-failed 2>/dev/null \
      | tail -100)" || log_tail=""
  fi

  jq -cn \
    --arg repo          "$repo" \
    --arg pr_title      "$pr_title" \
    --argjson retry     "$retry_attempts" \
    --arg log_tail      "$log_tail" \
    '{repo:$repo, pr_title:$pr_title, retry_attempts:$retry, log_tail:$log_tail}' \
  | run_ai_bridge triage-failure
}

list_candidate_prs() {
  local allowed_bots_json="$1"
  local repo_url repo
  local lines=()
  local pr_json filtered open_count eligible_count

  for repo_url in "${REPOSITORIES[@]}"; do
    repo="$(normalize_repo_url "$repo_url")"
    verify_repository_access "$repo"

    log INFO "Listing open PRs for $repo"
    if ! pr_json="$(run_gh gh pr list --repo "$repo" --state open --limit 100 --json number,title,url,updatedAt,isDraft,author,body)"; then
      return 1
    fi

    open_count="$(jq 'length' <<<"$pr_json")"
    filtered="$(jq -r --arg repo "$repo" --argjson bots "$allowed_bots_json" '
      .[]
      | select(.isDraft | not)
      | select(.author != null)
      | select(
          .author.login as $login
          | ($bots | index($login)) != null
            or ($bots | index(($login | sub("^app/"; "") | sub("\\[bot\\]$"; "")))) != null
        )
      | ((.title + " " + (.body // ""))
          | test("CVE-[0-9]{4}-[0-9]+|GHSA-[a-z0-9-]+|security advisory|security vulnerability|security fix"; "i")
        ) as $is_security
      | [ $repo, (.number | tostring), .author.login, .updatedAt, .url,
          (.title | gsub("[\t\n\r]"; " ")),
          (if $is_security then "0" else "1" end) ]
      | @tsv
    ' <<<"$pr_json")"

    eligible_count="$(awk 'NF {count += 1} END {print count + 0}' <<<"$filtered")"
    log INFO "Found $open_count open PR(s) in $repo; eligible bot PR(s)=$eligible_count"

    if [[ -n "$filtered" ]]; then
      lines+=("$filtered")
    fi
  done

  if [[ ${#lines[@]} -eq 0 ]]; then
    return 0
  fi

  local all_sorted deduped total_count deduped_count final_candidates final_count dropped_by_dedup dropped_by_limit
  all_sorted="$(printf '%s\n' "${lines[@]}" | sort -t $'\t' -k7,7 -k4,4)"
  deduped="$(awk -F $'\t' '!seen[$1]++' <<<"$all_sorted")"
  total_count="$(awk 'NF {c++} END {print c+0}' <<<"$all_sorted")"
  deduped_count="$(awk 'NF {c++} END {print c+0}' <<<"$deduped")"
  dropped_by_dedup=$(( total_count - deduped_count ))
  if (( dropped_by_dedup > 0 )); then
    log INFO "Dropped $dropped_by_dedup eligible PR(s): only the most recently updated PR per repository is selected"
  fi

  final_candidates="$(head -n "$MAX_OPEN_PRS_PER_RUN" <<<"$deduped")"
  final_count="$(awk 'NF {c++} END {print c+0}' <<<"$final_candidates")"
  dropped_by_limit=$(( deduped_count - final_count ))
  if (( dropped_by_limit > 0 )); then
    log INFO "Dropped $dropped_by_limit eligible PR(s): MAX_OPEN_PRS_PER_RUN=$MAX_OPEN_PRS_PER_RUN cap reached"
  fi

  printf '%s\n' "$final_candidates"
}

process_pr_job() {
  local repo_name="$1"
  local pr_number="$2"
  local pr_author="$3"
  local updated_at="$4"
  local pr_url="$5"
  local pr_title="$6"
  local start_epoch outcome duration

  start_epoch="$(date +%s)"

  if ! acquire_repo_lock "$repo_name"; then
    log WARN "Skipping $repo_name PR #$pr_number because another PR from the same repository is already being processed"
    _write_audit_entry "$repo_name" "$pr_number" "$pr_author" "lock_skipped" 0
    return 0
  fi

  trap 'release_repo_lock "$repo_name"' RETURN

  log INFO "Selected candidate $repo_name PR #$pr_number by $pr_author: ${pr_title}"
  if process_pr "$repo_name" "$pr_number" "$pr_url"; then
    outcome="success"
  else
    outcome="failed"
  fi

  duration=$(( $(date +%s) - start_epoch ))
  _write_audit_entry "$repo_name" "$pr_number" "$pr_author" "$outcome" "$duration"

  [[ "$outcome" == "success" ]]
}

fetch_pr_json() {
  local repo="$1"
  local pr_number="$2"
  run_gh gh api "repos/$repo/pulls/$pr_number"
}

fetch_pr_reviews_json() {
  local repo="$1"
  local pr_number="$2"
  run_gh gh api "repos/$repo/pulls/$pr_number/reviews?per_page=100"
}

fetch_pr_compare_json() {
  local repo="$1"
  local pr_json="$2"

  local base_sha head_sha
  base_sha="$(jq -r '.base.sha // empty' <<<"$pr_json")"
  head_sha="$(jq -r '.head.sha // empty' <<<"$pr_json")"

  if [[ -z "$base_sha" || -z "$head_sha" ]]; then
    log ERROR "Cannot compare PR branches because base/head SHA metadata is incomplete"
    return 1
  fi

  run_gh gh api "repos/$repo/compare/$base_sha...$head_sha"
}

fetch_workflow_runs_json() {
  local repo="$1"
  local head_sha="$2"
  run_gh gh api "repos/$repo/actions/runs?head_sha=$head_sha&per_page=100"
}

fetch_check_runs_json() {
  local repo="$1"
  local head_sha="$2"
  run_gh gh api -H "Accept: application/vnd.github+json" "repos/$repo/commits/$head_sha/check-runs?per_page=100"
}

fetch_status_json() {
  local repo="$1"
  local head_sha="$2"
  run_gh gh api "repos/$repo/commits/$head_sha/status"
}

fetch_repo_json() {
  local repo="$1"
  run_gh gh api "repos/$repo"
}

pr_has_active_approval() {
  local reviews_json="$1"

  jq -e '
    reduce .[] as $review ({};
      ($review.user.login // "") as $login
      | if $login == "" then .
        elif ($review.state // "") == "APPROVED" then .[$login] = true
        elif (($review.state // "") | IN("CHANGES_REQUESTED", "DISMISSED")) then .[$login] = false
        else .
        end
    )
    | to_entries
    | any(.value == true)
  ' <<<"$reviews_json" >/dev/null
}

pr_needs_rebase() {
  local compare_json="$1"
  local compare_status
  compare_status="$(jq -r '.status // "unknown"' <<<"$compare_json")"

  case "$compare_status" in
    behind|diverged)
      return 0
      ;;
    ahead|identical)
      return 1
      ;;
    *)
      log WARN "Unexpected compare status while checking whether PR branch is behind base: $compare_status"
      return 1
      ;;
  esac
}

merge_flag_for_strategy() {
  local strategy="$1"

  case "$strategy" in
    merge) printf '%s\n' "--merge" ;;
    rebase) printf '%s\n' "--rebase" ;;
    squash) printf '%s\n' "--squash" ;;
    *) return 1 ;;
  esac
}

repo_allows_merge_strategy() {
  local repo_json="$1"
  local strategy="$2"
  local jq_expr

  case "$strategy" in
    merge) jq_expr='.allow_merge_commit' ;;
    rebase) jq_expr='.allow_rebase_merge' ;;
    squash) jq_expr='.allow_squash_merge' ;;
    *) return 1 ;;
  esac

  [[ "$(jq -r "$jq_expr" <<<"$repo_json")" == "true" ]]
}

select_merge_strategy() {
  local repo_json="$1"
  local preferred_strategy="$2"
  local candidate

  if repo_allows_merge_strategy "$repo_json" "$preferred_strategy"; then
    printf '%s\n' "$preferred_strategy"
    return 0
  fi

  for candidate in squash merge rebase; do
    [[ "$candidate" == "$preferred_strategy" ]] && continue
    if repo_allows_merge_strategy "$repo_json" "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

log_check_snapshot() {
  local repo="$1"
  local head_sha="$2"
  local workflow_runs_json="$3"
  local check_runs_json="$4"
  local status_json="$5"

  local actions_pending actions_failed external_pending external_failed status_pending status_failed
  actions_pending="$(jq '[.workflow_runs[] | select(.status != "completed")] | length' <<<"$workflow_runs_json")"
  actions_failed="$(jq '[.workflow_runs[] | select(.status == "completed" and (.conclusion | IN("failure", "timed_out", "action_required", "cancelled", "startup_failure", "stale")))] | length' <<<"$workflow_runs_json")"
  external_pending="$(jq '[.check_runs[] | select((.app.slug // "") != "github-actions") | select(.status != "completed")] | length' <<<"$check_runs_json")"
  external_failed="$(jq '[.check_runs[] | select((.app.slug // "") != "github-actions") | select(.status == "completed" and (.conclusion | IN("failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale")))] | length' <<<"$check_runs_json")"
  status_pending="$(jq '[.statuses[] | select(.state == "pending")] | length' <<<"$status_json")"
  status_failed="$(jq '[.statuses[] | select(.state == "failure" or .state == "error")] | length' <<<"$status_json")"

  log INFO "Check snapshot for $repo@$head_sha: actions_pending=$actions_pending actions_failed=$actions_failed external_pending=$external_pending external_failed=$external_failed status_pending=$status_pending status_failed=$status_failed"
}

failed_actions_run_ids() {
  local workflow_runs_json="$1"
  jq -r '
    .workflow_runs[]
    | select(.status == "completed")
    | select(.conclusion | IN("failure", "timed_out", "action_required", "cancelled", "startup_failure", "stale"))
    | .id
  ' <<<"$workflow_runs_json"
}

has_pending_checks() {
  local workflow_runs_json="$1"
  local check_runs_json="$2"
  local status_json="$3"

  local pending_count
  pending_count="$(jq -n \
    --argjson workflows "$workflow_runs_json" \
    --argjson checks "$check_runs_json" \
    --argjson statuses "$status_json" '
      ([ $workflows.workflow_runs[] | select(.status != "completed") ] | length)
      + ([ $checks.check_runs[] | select((.app.slug // "") != "github-actions") | select(.status != "completed") ] | length)
      + ([ $statuses.statuses[] | select(.state == "pending") ] | length)
    ' )"
  [[ "$pending_count" -gt 0 ]]
}

has_failed_non_actions_checks() {
  local check_runs_json="$1"
  local status_json="$2"

  local failed_count
  failed_count="$(jq -n \
    --argjson checks "$check_runs_json" \
    --argjson statuses "$status_json" '
      ([ $checks.check_runs[]
         | select((.app.slug // "") != "github-actions")
         | select(.status == "completed")
         | select(.conclusion | IN("failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale")) ] | length)
      + ([ $statuses.statuses[] | select(.state == "failure" or .state == "error") ] | length)
    ' )"
  [[ "$failed_count" -gt 0 ]]
}

rerun_failed_workflows() {
  local repo="$1"
  local workflow_runs_json="$2"
  local run_ids=()
  local run_id

  while IFS= read -r run_id; do
    [[ -n "$run_id" ]] || continue
    run_ids+=("$run_id")
  done < <(failed_actions_run_ids "$workflow_runs_json")

  if [[ ${#run_ids[@]} -eq 0 ]]; then
    return 1
  fi

  for run_id in "${run_ids[@]}"; do
    log WARN "Re-running failed workflow run $run_id in $repo"
    run_gh gh run rerun "$run_id" --repo "$repo" --failed >/dev/null
  done

  return 0
}

clone_repo_for_rebase() {
  local repo="$1"
  local target_dir="$2"
  run_gh gh repo clone "$repo" "$target_dir" -- --quiet >/dev/null
}

rebase_pr_branch() {
  local repo="$1"
  local pr_json="$2"

  local base_repo head_repo base_branch head_branch head_sha worktree
  base_repo="$(jq -r '.base.repo.full_name // empty' <<<"$pr_json")"
  head_repo="$(jq -r '.head.repo.full_name // empty' <<<"$pr_json")"
  base_branch="$(jq -r '.base.ref' <<<"$pr_json")"
  head_branch="$(jq -r '.head.ref' <<<"$pr_json")"
  head_sha="$(jq -r '.head.sha' <<<"$pr_json")"

  if [[ -z "$base_repo" || -z "$head_repo" || -z "$base_branch" || -z "$head_branch" || -z "$head_sha" ]]; then
    log ERROR "Cannot rebase because PR metadata is incomplete"
    return 1
  fi

  if [[ "$base_repo" != "$head_repo" ]]; then
    log WARN "Skipping rebase for cross-repository PR branch $head_repo:$head_branch"
    return 1
  fi

  worktree="$WORK_ROOT/${repo//\//-}-${head_branch//\//-}"
  rm -rf -- "$worktree"
  clone_repo_for_rebase "$repo" "$worktree"

  log INFO "Attempting rebase of $repo:$head_branch onto $base_branch"
  git -C "$worktree" fetch --quiet origin "$base_branch" "$head_branch"
  git -C "$worktree" checkout --quiet -B "$head_branch" "origin/$head_branch"

  if ! git -C "$worktree" rebase "origin/$base_branch" >/dev/null 2>&1; then
    git -C "$worktree" rebase --abort >/dev/null 2>&1 || true
    log ERROR "Rebase failed for $repo:$head_branch onto $base_branch"
    return 1
  fi

  if [[ "$(git -C "$worktree" rev-parse HEAD)" == "$head_sha" ]]; then
    log INFO "Rebase check found no new commits for $repo:$head_branch"
    return 0
  fi

  git -C "$worktree" push --force-with-lease origin "HEAD:$head_branch" >/dev/null
  log INFO "Rebase push completed for $repo:$head_branch"
  return 0
}

wait_for_mergeable_state() {
  local repo="$1"
  local pr_number="$2"
  local pr_json mergeable_state mergeable tries=0

  while true; do
    if ! pr_json="$(fetch_pr_json "$repo" "$pr_number")"; then
      return 1
    fi
    mergeable_state="$(jq -r '.mergeable_state // "unknown"' <<<"$pr_json")"
    mergeable="$(jq -r 'if .mergeable == null then "null" elif .mergeable then "true" else "false" end' <<<"$pr_json")"

    if [[ "$mergeable" != "null" && "$mergeable_state" != "unknown" ]]; then
      printf '%s\n' "$pr_json"
      return 0
    fi

    tries=$((tries + 1))
    if [[ "$tries" -ge 10 ]]; then
      printf '%s\n' "$pr_json"
      return 0
    fi

    log INFO "Waiting for GitHub to compute mergeability for $repo PR #$pr_number"
    sleep 10
  done
}

merge_pr() {
  local repo="$1"
  local pr_number="$2"
  local head_sha="$3"

  local repo_json selected_strategy merge_flag

  repo_json="$(fetch_repo_json "$repo")"
  if ! selected_strategy="$(select_merge_strategy "$repo_json" "$MERGE_STRATEGY")"; then
    log ERROR "No allowed merge strategy is enabled for $repo"
    return 1
  fi

  if [[ "$selected_strategy" != "$MERGE_STRATEGY" ]]; then
    log WARN "Configured merge strategy $MERGE_STRATEGY is not allowed in $repo; falling back to $selected_strategy"
  fi

  if ! merge_flag="$(merge_flag_for_strategy "$selected_strategy")"; then
    die "Unsupported merge strategy: $selected_strategy"
  fi

  log INFO "Merging $repo PR #$pr_number using strategy $selected_strategy"
  run_gh gh pr merge "$pr_number" --repo "$repo" "$merge_flag" --match-head-commit "$head_sha" >/dev/null
}

approve_pr() {
  local repo="$1"
  local pr_number="$2"

  log INFO "Submitting approval for $repo PR #$pr_number"
  run_gh gh pr review "$pr_number" --repo "$repo" --approve --body "$APPROVE_COMMENT" >/dev/null
}

process_pr() {
  local repo="$1"
  local pr_number="$2"
  local pr_url="$3"

  local rerun_attempts=0
  local rebase_attempted=false
  local approval_attempted=false
  local pr_json author_login title head_sha mergeable_state compare_json workflow_runs_json check_runs_json status_json reviews_json failed_action_count
  local risk_json risk_level risk_reason should_merge triage_json triage_recommendation triage_reason

  log INFO "Starting PR processing for $repo PR #$pr_number ($pr_url)"

  while true; do
    if ! pr_json="$(wait_for_mergeable_state "$repo" "$pr_number")"; then
      return 1
    fi
    author_login="$(jq -r '.user.login' <<<"$pr_json")"
    title="$(jq -r '.title' <<<"$pr_json")"
    head_sha="$(jq -r '.head.sha' <<<"$pr_json")"
    mergeable_state="$(jq -r '.mergeable_state // "unknown"' <<<"$pr_json")"

    if ! is_allowed_bot_login "$author_login"; then
      log WARN "Skipping $repo PR #$pr_number because author $author_login is not allowed"
      return 0
    fi

    if ! compare_json="$(fetch_pr_compare_json "$repo" "$pr_json")"; then
      return 1
    fi

    if pr_needs_rebase "$compare_json"; then
      if [[ "$rebase_attempted" == true ]]; then
        log ERROR "PR remains behind after rebase attempt for $repo PR #$pr_number"
        return 1
      fi

      if rebase_pr_branch "$repo" "$pr_json"; then
        rebase_attempted=true
        log INFO "Rebase succeeded for $repo PR #$pr_number; refreshing PR state before inspecting checks"
        sleep 15
        continue
      fi

      log ERROR "Unable to rebase $repo PR #$pr_number"
      return 1
    fi

    if ! workflow_runs_json="$(fetch_workflow_runs_json "$repo" "$head_sha")"; then
      return 1
    fi
    if ! check_runs_json="$(fetch_check_runs_json "$repo" "$head_sha")"; then
      return 1
    fi
    if ! status_json="$(fetch_status_json "$repo" "$head_sha")"; then
      return 1
    fi
    log_check_snapshot "$repo" "$head_sha" "$workflow_runs_json" "$check_runs_json" "$status_json"

    if has_pending_checks "$workflow_runs_json" "$check_runs_json" "$status_json"; then
      log INFO "Checks still running for $repo PR #$pr_number ($title); sleeping for $ACTIVE_CHECK_POLL_SECONDS second(s)"
      sleep "$ACTIVE_CHECK_POLL_SECONDS"
      continue
    fi

    failed_action_count="$(failed_actions_run_ids "$workflow_runs_json" | awk 'NF {count += 1} END {print count + 0}')"
    if [[ "$failed_action_count" -gt 0 ]]; then
      if (( rerun_attempts >= MAX_FAILED_CHECK_RERUNS )); then
        if [[ "${AI_ENABLED:-false}" == "true" && "${AI_FAILURE_TRIAGE:-true}" == "true" ]]; then
          log INFO "Consulting AI failure triage for $repo PR #$pr_number after $rerun_attempts rerun(s)"
          if triage_json="$(triage_pr_ci_failure "$repo" "$pr_number" "$title" "$rerun_attempts" "$workflow_runs_json" 2>/dev/null)"; then
            triage_recommendation="$(jq -r '.recommendation' <<<"$triage_json")"
            triage_reason="$(jq -r '.reason' <<<"$triage_json")"
            log INFO "AI triage for $repo PR #$pr_number: $(jq -r '.failure_type' <<<"$triage_json") → $triage_recommendation: $triage_reason"
            case "$triage_recommendation" in
              retry)
                log WARN "AI triage: authorising one additional retry for $repo PR #$pr_number"
                rerun_failed_workflows "$repo" "$workflow_runs_json"
                sleep "$POST_RERUN_POLL_SECONDS"
                continue
                ;;
              skip)
                log WARN "AI triage: infrastructure issue detected for $repo PR #$pr_number; skipping this run"
                return 0
                ;;
              escalate)
                run_gh gh pr comment "$pr_number" --repo "$repo" \
                  --body "CI failure needs human attention: $triage_reason" >/dev/null || true
                ;;
            esac
          else
            log WARN "AI failure triage unavailable for $repo PR #$pr_number; using default behaviour"
          fi
        fi
        log ERROR "Reached rerun limit ($MAX_FAILED_CHECK_RERUNS) for $repo PR #$pr_number"
        return 1
      fi

      rerun_attempts=$((rerun_attempts + 1))
      rerun_failed_workflows "$repo" "$workflow_runs_json"
      log WARN "Triggered failed workflow rerun attempt $rerun_attempts/$MAX_FAILED_CHECK_RERUNS for $repo PR #$pr_number; rechecking in $POST_RERUN_POLL_SECONDS second(s)"
      sleep "$POST_RERUN_POLL_SECONDS"
      continue
    fi

    if has_failed_non_actions_checks "$check_runs_json" "$status_json"; then
      log ERROR "Non-GitHub-Actions checks are failing for $repo PR #$pr_number; manual intervention required"
      return 1
    fi

    case "$mergeable_state" in
      clean|has_hooks|unstable)
        if [[ "$AUTO_MERGE" == "true" ]]; then
          if [[ "${AI_ENABLED:-false}" == "true" && "${AI_RISK_CLASSIFY:-true}" == "true" ]]; then
            log INFO "Consulting AI risk classification for $repo PR #$pr_number"
            if risk_json="$(classify_pr_risk "$repo" "$pr_json" 2>/dev/null)"; then
              risk_level="$(jq -r '.risk_level'       <<<"$risk_json")"
              risk_reason="$(jq -r '.reason'          <<<"$risk_json")"
              should_merge="$(jq -r '.should_auto_merge' <<<"$risk_json")"
              log INFO "AI risk for $repo PR #$pr_number: $risk_level — $risk_reason"
              if [[ "$should_merge" == "false" ]]; then
                run_gh gh pr comment "$pr_number" --repo "$repo" \
                  --body "Auto-merge skipped — AI risk assessment: **$risk_level**. $risk_reason" >/dev/null || true
                log WARN "AI blocked auto-merge for $repo PR #$pr_number (risk=$risk_level)"
                return 0
              fi
            else
              log WARN "AI risk classification failed for $repo PR #$pr_number; proceeding with merge"
            fi
          fi
          merge_pr "$repo" "$pr_number" "$head_sha"
          log INFO "Merged $repo PR #$pr_number successfully"
        else
          log INFO "PR $repo #$pr_number is ready to merge but AUTO_MERGE=false"
        fi
        return 0
        ;;
      blocked)
        if [[ "$AUTO_APPROVE" == "true" && "$approval_attempted" == "false" ]]; then
          if ! reviews_json="$(fetch_pr_reviews_json "$repo" "$pr_number")"; then
            return 1
          fi

          if pr_has_active_approval "$reviews_json"; then
            approval_attempted=true
            log INFO "Skipping approval for $repo PR #$pr_number because an active approval already exists"
          elif approve_pr "$repo" "$pr_number"; then
            approval_attempted=true
            log INFO "Approval submitted for $repo PR #$pr_number; re-checking mergeability"
            sleep 10
            continue
          else
            approval_attempted=true
            log WARN "Automatic approval failed for $repo PR #$pr_number"
          fi
        fi

        log WARN "PR $repo #$pr_number is blocked by repository policy or review requirements"
        return 0
        ;;
      dirty)
        log ERROR "PR $repo #$pr_number has merge conflicts"
        return 1
        ;;
      draft)
        log INFO "PR $repo #$pr_number is draft; skipping"
        return 0
        ;;
      *)
        log WARN "PR $repo #$pr_number is not mergeable yet (mergeable_state=$mergeable_state)"
        return 0
        ;;
    esac
  done
}

main() {
  require_command gh
  require_command git
  require_command jq

  load_config
  RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
  WORK_ROOT="$(mktemp -d)"

  local allowed_bots_json
  allowed_bots_json="$(build_allowed_bots_json)"

  log INFO "Processing up to $MAX_OPEN_PRS_PER_RUN eligible PR(s) in this run"

  local candidates
  if ! candidates="$(list_candidate_prs "$allowed_bots_json")"; then
    die "Failed to list candidate PRs"
  fi

  if [[ -z "$candidates" ]]; then
    log INFO "No eligible bot PRs found"
    return 0
  fi

  local repo_name pr_number pr_author updated_at pr_url pr_title _security_priority processed_count=0 failed_count=0 job_count=0
  local -a job_pids=() job_labels=()

  log INFO "Starting parallel processing for up to $MAX_OPEN_PRS_PER_RUN repository-scoped PR job(s)"

  while IFS=$'\t' read -r repo_name pr_number pr_author updated_at pr_url pr_title _security_priority; do
    [[ -n "$repo_name" ]] || continue
    process_pr_job "$repo_name" "$pr_number" "$pr_author" "$updated_at" "$pr_url" "$pr_title" &
    job_pids+=("$!")
    job_labels+=("$repo_name PR #$pr_number")
    job_count=$((job_count + 1))
  done <<<"$candidates"

  log INFO "Launched $job_count parallel PR job(s)"

  local job_index job_pid job_label job_exit_code
  for job_index in "${!job_pids[@]}"; do
    job_pid="${job_pids[$job_index]}"
    job_label="${job_labels[$job_index]}"

    if wait "$job_pid"; then
      processed_count=$((processed_count + 1))
      log INFO "Completed $job_label successfully"
    else
      job_exit_code=$?
      failed_count=$((failed_count + 1))
      log WARN "Job failed for $job_label with exit code $job_exit_code"
    fi
  done

  log INFO "Run completed. Successful jobs=$processed_count; failures=$failed_count; parallel_limit=$MAX_OPEN_PRS_PER_RUN"
}

main "$@"
