#!/usr/bin/env bash
# After a ci (or release) run finishes: re-run it when GitHub dropped the
# macOS job without ever giving it a runner, and, for ci, post the outcome
# where it's seen (a sticky comment on the PR, or a comment on the commit for
# master). A release run is only retried; its result is on the release.
#
# Usage: ci-retry.sh RUN_ID [--dry-run]
# Needs GH_TOKEN and GITHUB_REPOSITORY. --dry-run prints what it would do.
set -euo pipefail

RUN_ID="$1"
DRY_RUN="${2:-}"
REPO="$GITHUB_REPOSITORY"
# Each attempt waits up to ~15 min for a runner before GitHub drops it.
# GitHub's macOS pools (Intel included) have been short since November 2026,
# so space the attempts out: six attempts ten minutes apart give a job
# about two and a half hours to find a Mac.
MAX_ATTEMPTS=6
RETRY_DELAY_SECONDS=600
MARKER="<!-- quill-ci-status -->"

act() {
  if [ "$DRY_RUN" = "--dry-run" ]; then echo "[dry-run] $*"; else "$@"; fi
}

evaluate() {
  run=$(gh api "repos/$REPO/actions/runs/$RUN_ID")
  conclusion=$(jq -r '.conclusion // "none"' <<<"$run")
  attempt=$(jq -r '.run_attempt' <<<"$run")
  sha=$(jq -r '.head_sha' <<<"$run")
  branch=$(jq -r '.head_branch' <<<"$run")
  event=$(jq -r '.event' <<<"$run")
  url=$(jq -r '.html_url' <<<"$run")
  echo "run $RUN_ID: $event on $branch @ ${sha:0:7}, attempt $attempt, $conclusion"

  # Why each job ended, from its annotations: GitHub writes "not acquired by
  # Runner" when no runner ever took the job, and "higher priority waiting
  # request" when a newer push cancelled it. Only the first is worth a re-run.
  jobs=$(gh api "repos/$REPO/actions/runs/$RUN_ID/attempts/$attempt/jobs" --jq '.jobs')
  dropped=0
  superseded=0
  for job in $(jq -r '.[] | select(.conclusion == "cancelled" or .conclusion == "failure") | .id' <<<"$jobs"); do
    notes=$(gh api "repos/$REPO/check-runs/$job/annotations" --jq '.[].message' 2>/dev/null || true)
    if grep -q "not acquired by Runner" <<<"$notes"; then dropped=1; fi
    if grep -q "higher priority waiting request" <<<"$notes"; then superseded=1; fi
  done
  runner=$(jq -r '[.[].labels[]] | unique | join(", ")' <<<"$jobs")
  failed_steps=$(jq -r '[.[].steps[]? | select(.conclusion == "failure") | .name] | join("; ")' <<<"$jobs")
  echo "dropped=$dropped superseded=$superseded runner=$runner failed_steps=$failed_steps"

  if [ "$superseded" = 1 ] && [ "$dropped" = 0 ]; then
    echo "cancelled by a newer run; nothing to do"
    exit 0
  fi

  # The PR this run tested, if any. pull_requests is empty for some events, so
  # fall back to the open PR whose head is this branch.
  pr=$(jq -r '.pull_requests[0].number // empty' <<<"$run")
  if [ -z "$pr" ] && [ "$branch" != "master" ]; then
    pr=$(gh api "repos/$REPO/pulls?state=open&head=${REPO%%/*}:$branch" --jq '.[0].number // empty')
  fi
  # A run started by hand (workflow_dispatch) was asked for on purpose, often
  # with inputs the PR run didn't have (e.g. long_session), so it is always
  # retried, whatever state its PR is in, and never stood in for by another
  # run's pass.
  manual=0
  [ "$event" = "workflow_dispatch" ] && manual=1
  # A release build (release.yml) has no PR and its own outcome: retry it
  # like a manual run, and never let it overwrite the PR's "Mac tests"
  # comment.
  workflow=$(jq -r '.name' <<<"$run")
  if [ "$workflow" != "ci" ]; then
    manual=1
    pr=""
  fi

  # A merged or closed PR needs no more runs or comments.
  if [ "$manual" = 0 ] && [ -n "$pr" ] && [ "$(gh api "repos/$REPO/pulls/$pr" --jq '.state')" != "open" ]; then
    echo "PR #$pr is no longer open; nothing to do"
    if [ "$DRY_RUN" != "--dry-run" ]; then exit 0; fi
  fi
  if [ "$manual" = 0 ] && [ -z "$pr" ] && [ "$branch" != "master" ]; then
    echo "no open PR for $branch; nothing to do"
    if [ "$DRY_RUN" != "--dry-run" ]; then exit 0; fi
  fi

  # The same commit is often tested twice (the PR run and a manual
  # dispatch). If another ci run already passed on it, that is the result:
  # don't re-run a dropped duplicate, and don't overwrite the pass.
  passed=$(gh api "repos/$REPO/actions/runs?head_sha=$sha&status=success&per_page=50" \
    --jq "[.workflow_runs[] | select(.name == \"ci\" and .id != $RUN_ID)][0].html_url // empty")
  if [ "$manual" = 0 ] && [ -n "$passed" ] && [ "$conclusion" != "success" ]; then
    echo "another ci run already passed on ${sha:0:7}: $passed"
    url="$passed"
    conclusion=success
    dropped=0
  fi

  # Only retry or report on the commit that is still the head: an older run
  # finishing late must not overwrite the status of a newer one.
  if [ -n "$pr" ] && [ "$manual" = 0 ]; then
    current=$(gh api "repos/$REPO/pulls/$pr" --jq '.head.sha')
  else
    current=$(gh api "repos/$REPO/branches/$branch" --jq '.commit.sha' 2>/dev/null || echo "$sha")
  fi
  if [ "$current" != "$sha" ]; then
    echo "${sha:0:7} is no longer the head of $branch (${current:0:7}); nothing to do"
    # A dry run goes on, so the logic can be checked against old runs.
    if [ "$DRY_RUN" != "--dry-run" ]; then exit 0; fi
  fi
}

post() {
  local line="$1"
  if [ "$workflow" != "ci" ]; then echo "$workflow: $line"; return 0; fi
  local body="$MARKER
$line

[Run details and summary]($url)"
  echo "$body"
  if [ -n "$pr" ]; then
    existing=$(gh api "repos/$REPO/issues/$pr/comments?per_page=100" \
      --jq "[.[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"$MARKER\")))][0].id // empty")
    if [ -n "$existing" ]; then
      act gh api -X PATCH "repos/$REPO/issues/comments/$existing" -f body="$body" --silent
    else
      act gh api -X POST "repos/$REPO/issues/$pr/comments" -f body="$body" --silent
    fi
  elif [ "$branch" = "master" ] && [ "${2:-}" = "notify" ]; then
    # master has no PR to comment on; a commit comment shows on the commit
    # page and notifies whoever pushed it. Passing runs stay quiet.
    act gh api -X POST "repos/$REPO/commits/$sha/comments" -f body="$body" --silent
  fi
}

# Re-run and wait here rather than relying on the re-run's own completion to
# start this workflow again: runs re-requested with GITHUB_TOKEN may not fire
# further workflow_run events.
while true; do
  evaluate
  short=${sha:0:7}
  if [ "$dropped" = 1 ] && [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
    post "⏳ **No Mac was free** for \`$short\` (attempt $attempt of $MAX_ATTEMPTS). Re-running automatically."
    if [ "$DRY_RUN" = "--dry-run" ]; then echo "[dry-run] would wait, re-run and wait"; exit 0; fi
    sleep "$RETRY_DELAY_SECONDS"
    gh api -X POST "repos/$REPO/actions/runs/$RUN_ID/rerun-failed-jobs" --silent
    for _ in $(seq 1 60); do
      sleep 60
      state=$(gh api "repos/$REPO/actions/runs/$RUN_ID" --jq '[.status, .run_attempt] | join(" ")')
      [ "$state" = "completed $((attempt + 1))" ] && break
    done
    continue
  fi
  case "$conclusion/$dropped" in
    success/*) post "✅ **Mac tests passed** on \`$short\` ($runner)." ;;
    */1) post "⚠️ **No Mac was free** for \`$short\` after $MAX_ATTEMPTS attempts. Re-run it from the Actions tab, or dispatch \`ci\` with another runner." notify ;;
    failure/*) post "❌ **Mac tests failed** on \`$short\` ($runner): ${failed_steps:-see the run}." notify ;;
    *) post "❔ Mac tests ended as \`$conclusion\` on \`$short\` ($runner)." ;;
  esac
  break
done
