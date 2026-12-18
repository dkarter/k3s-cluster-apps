#!/usr/bin/env bash
set -euo pipefail

bot_login=${RENOVATE_BOT_LOGIN:-renovate[bot]}

# The agent's output is evidence, not authority to bypass these checks.
reviewed_sha=$(jq -er '.reviewed_sha' <<<"$RESULT")

pr=$(gh api "repos/$REPO/pulls/$PR_NUMBER")
head=$(jq -r '.head.sha' <<<"$pr")
base=$(jq -r '.base.sha' <<<"$pr")
if [ "$(jq -r '.state' <<<"$pr")" != open ] ||
  [ "$(jq -r '.user.login' <<<"$pr")" != "$bot_login" ] ||
  [ "$(jq -r '.base.ref' <<<"$pr")" != main ] ||
  [ "$(jq -r '.head.repo.full_name == .base.repo.full_name' <<<"$pr")" != true ] ||
  [ "$(jq -r '[.labels[].name] | index("renovate-unsafe") != null' <<<"$pr")" = true ]; then
  echo 'PR is no longer eligible; refusing to act' >&2
  exit 1
fi
if [ "$head" != "$reviewed_sha" ]; then
  echo 'PR head changed after the review; defer until the next run'
  exit 0
fi

# Allow only existing SHA-pinned action reference changes in workflow files.
# All other workflow/validation changes still require human review. Inspect
# complete patches and line counts; a missing/truncated patch fails closed.
files=$(gh api --paginate "repos/$REPO/pulls/$PR_NUMBER/files?per_page=100" \
  --jq '.[]' | jq -sc '.')
RESULT=$(jq -n --argjson result "$RESULT" --argjson files "$files" \
  --arg repo "$REPO" --arg base "$base" --arg head "$head" \
  '{result: $result, files: $files, repo: $repo, base: $base, head: $head}' |
  python3 .github/scripts/renovate_safety.py assess)
verdict=$(jq -er '.verdict' <<<"$RESULT")
body=$(mktemp)
trap 'rm -f "$body"' EXIT
python3 .github/scripts/renovate_safety.py comment <<<"$RESULT" >"$body"
gh pr comment "$PR_NUMBER" --repo "$REPO" --body-file "$body"

if [ "$verdict" = unsafe ]; then
  if [ "$(gh label list --repo "$REPO" --limit 1000 --json name \
    --jq 'any(.[]; .name == "renovate-unsafe")')" != true ]; then
    gh label create renovate-unsafe --repo "$REPO" \
      --description 'Requires human review before deployment' --color B60205 ||
      test "$(gh label list --repo "$REPO" --limit 1000 --json name \
        --jq 'any(.[]; .name == "renovate-unsafe")')" = true
  fi
  gh pr edit "$PR_NUMBER" --repo "$REPO" --add-label renovate-unsafe
  exit 0
fi

if [ "$verdict" != safe ]; then
  echo 'Unrecognized verdict' >&2
  exit 1
fi

# A changed head is expected only if the repair step pushed a fix; a later push
# during CI invalidates this review. GitHub checks are tied to this exact head SHA.
# Repair commits use GITHUB_TOKEN, which starts no pull_request CI, so the repair
# step dispatches CI on the branch instead. That run tests the branch alone, which
# matches the merge result only when the branch already contains the base.
branch=$(jq -r '.head.ref' <<<"$pr")
contains_base=$(gh api "repos/$REPO/compare/$base...$head" --jq '.behind_by == 0')
for attempt in $(seq 1 90); do
  current=$(gh api "repos/$REPO/pulls/$PR_NUMBER")
  if [ "$(jq -r '.head.sha' <<<"$current")" != "$head" ] ||
    [ "$(jq -r '.base.sha' <<<"$current")" != "$base" ]; then
    echo 'PR head or base changed since the review; defer until the next run'
    exit 0
  fi
  if [ "$(gh api "repos/$REPO/branches/main" --jq '.commit.sha')" != "$base" ]; then
    echo 'Main advanced since CI was run on this PR; defer until the next run'
    exit 0
  fi

  runs=$(gh api "repos/$REPO/actions/workflows/ci.yml/runs?head_sha=$head&per_page=100")
  run=$(jq -c --arg sha "$head" --arg base "$base" --argjson number "$PR_NUMBER" \
    --arg branch "$branch" --argjson contains_base "$contains_base" \
    '[.workflow_runs[] | select(.head_sha == $sha and
      ((.event == "pull_request" and any(.pull_requests[]; .number == $number and .base.sha == $base)) or
       (.event == "workflow_dispatch" and .head_branch == $branch and $contains_base)))] |
      sort_by(.created_at) | last // {}' <<<"$runs")
  run_id=$(jq -r '.id // empty' <<<"$run")
  if [ -n "$run_id" ]; then
    jobs=$(gh api --paginate "repos/$REPO/actions/runs/$run_id/jobs?per_page=100" \
      --jq '.jobs[]' | jq -sc '.')
    if [ "$(jq -r '.conclusion' <<<"$run")" = success ] &&
      jq -e '["Validate", "CRD Schema Annotations", "Values Schema Annotations", "Validator Tests"] as $required |
      all($required[]; . as $name | any($jobs[]; .name == $name and .conclusion == "success"))' \
        --argjson jobs "$jobs" -n >/dev/null; then
      break
    fi
    if [ "$(jq -r '.status' <<<"$run")" = completed ] &&
      [ "$(jq -r '.conclusion' <<<"$run")" != success ]; then
      gh pr comment "$PR_NUMBER" --repo "$REPO" \
        --body "Automated merge stopped: CI run $run_id failed on reviewed head $head. A human must investigate before merging."
      echo "CI run $run_id failed; not merging" >&2
      exit 1
    fi
  fi
  if [ "$attempt" -eq 90 ]; then
    gh pr comment "$PR_NUMBER" --repo "$REPO" \
      --body "Automated merge stopped: all four CI jobs did not pass on reviewed head $head within 30 minutes. A human must investigate before merging."
    echo 'Timed out waiting for all four CI jobs; not merging' >&2
    exit 1
  fi
  sleep 20
done

# Never use --admin or --auto: a later head must be reviewed again, not merged
# automatically. The repository ruleset enforces the required CI checks too.
current=$(gh api "repos/$REPO/pulls/$PR_NUMBER")
if [ "$(jq -r '.head.sha' <<<"$current")" != "$head" ] ||
  [ "$(jq -r '.base.sha' <<<"$current")" != "$base" ] ||
  [ "$(gh api "repos/$REPO/branches/main" --jq '.commit.sha')" != "$base" ] ||
  [ "$(jq -r '[.labels[].name] | index("renovate-unsafe") != null' <<<"$current")" = true ] ||
  [ "$(jq -r '.state' <<<"$current")" != open ]; then
  echo 'PR changed before merge; refusing to merge' >&2
  exit 1
fi
if [ "$(jq -r '.draft' <<<"$current")" = true ]; then
  # Renovate opens some updates as drafts. Make a safe, CI-verified update
  # mergeable only after the review and checks above have succeeded.
  gh pr ready "$PR_NUMBER" --repo "$REPO"
  # ready_for_review can start another required CI run on the same head.
  gh pr checks "$PR_NUMBER" --repo "$REPO" --required --watch --interval 20
  current=$(gh api "repos/$REPO/pulls/$PR_NUMBER")
  if [ "$(jq -r '.head.sha' <<<"$current")" != "$head" ] ||
    [ "$(jq -r '.base.sha' <<<"$current")" != "$base" ] ||
    [ "$(gh api "repos/$REPO/branches/main" --jq '.commit.sha')" != "$base" ] ||
    [ "$(jq -r '[.labels[].name] | index("renovate-unsafe") != null' <<<"$current")" = true ] ||
    [ "$(jq -r '.state' <<<"$current")" != open ] ||
    [ "$(jq -r '.draft' <<<"$current")" != false ]; then
    echo 'PR changed after becoming ready; refusing to merge' >&2
    exit 1
  fi
fi
gh pr merge "$PR_NUMBER" --repo "$REPO" --squash --match-head-commit "$head"
