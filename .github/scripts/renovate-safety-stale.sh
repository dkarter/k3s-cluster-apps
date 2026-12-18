#!/usr/bin/env bash
set -euo pipefail

# Exit 0 only when PR $1 carries a renovate-unsafe label that this workflow added
# for an older head. Discovery uses it to pick PRs for another review, and the
# review job checks it again right before removing the label, because another
# run may have reviewed and labeled the current head since discovery. Labels
# added by people, or covering the current head, keep the PR out of review.

number=$1
pr=$(gh api "repos/$REPO/pulls/$number")
if [ "$(jq '[.labels[].name] | index("renovate-unsafe") != null' <<<"$pr")" != true ]; then
  exit 1
fi
labeler=$(gh api --paginate "repos/$REPO/issues/$number/events?per_page=100" \
  --jq '.[] | select(.event == "labeled" and .label.name == "renovate-unsafe") | .actor.login' | tail -n 1)
# The gate writes "Reviewed head" after every agent-written field; take the last
# match so agent text earlier in the comment cannot supply the SHA.
reviewed=$(gh api --paginate "repos/$REPO/issues/$number/comments?per_page=100" \
  --jq '.[] | select(.user.login == "github-actions[bot]" and (.body | startswith("## Automated Renovate safety review"))) | [.body | match("(?m)^Reviewed head: .([0-9a-f]{40}).$"; "g")] | last | .captures[0].string // empty' | tail -n 1)
[ "$labeler" = 'github-actions[bot]' ] && [ -n "$reviewed" ] &&
  [ "$reviewed" != "$(jq -r '.head.sha' <<<"$pr")" ]
