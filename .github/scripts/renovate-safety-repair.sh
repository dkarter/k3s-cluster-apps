#!/usr/bin/env bash
set -euo pipefail

# Update only stale Helm values schema annotations on the reviewed head, using
# the trusted validator from main. Commits go through GitHub's API so they are
# signed. GITHUB_TOKEN commits start no pull_request CI, so dispatch CI on the
# branch; the finishing gate accepts that run only when the branch contains main.

result() {
  jq -cn --arg status "$1" --arg sha "$2" '{status: $status, head_sha: $sha}' |
    sed 's/^/result=/' >>"$GITHUB_OUTPUT"
}

blocked() {
  echo "$1; not repairing" >&2
  result blocked "$2"
  exit 0
}

pr=$(gh api "repos/$REPO/pulls/$PR_NUMBER")
head=$(jq -r '.head.sha' <<<"$pr")
branch=$(jq -r '.head.ref' <<<"$pr")
if [ "$head" != "$REVIEWED_SHA" ]; then
  blocked 'PR head changed after the review' "$head"
fi

# Resolve tools from the trusted checkout; the PR's own mise config is untrusted.
trusted=$PWD
PATH="$(mise where elixir)/bin:$(mise where erlang)/bin:$PATH"
export MISE_TRUSTED_CONFIG_PATHS=
cd "$PR_DIR"
test "$(git rev-parse HEAD)" = "$REVIEWED_SHA"
# Dispatched CI tests the branch alone, which the gate accepts only when the
# branch contains main. Without that, a repair could never merge.
if ! git merge-base --is-ancestor origin/main HEAD; then
  blocked 'Branch is behind main; Renovate must rebase it first' "$REVIEWED_SHA"
fi
BASE_REF=origin/main elixir "$trusted/validate-values-schema-annotations.exs" --fix

# Check the edit before committing: the later workflow check runs only after
# the commit has landed. Each file must be a values.yml with exactly the
# schema annotation comment line replaced.
mapfile -d '' -t files < <(git diff -z --name-only)
if [ "${#files[@]}" -eq 0 ] || [ -n "$(git ls-files --others --exclude-standard)" ]; then
  blocked 'No annotation-only repair applies' "$REVIEWED_SHA"
fi
for file in "${files[@]}"; do
  if [[ $file != */values.yml ]] ||
    [ "$(git diff --numstat -- "$file" | cut -f1,2)" != $'1\t1' ] ||
    [ "$(git diff -U0 -- "$file" | grep -c "^[-+]# yaml-language-server: [$]schema=")" != 2 ]; then
    blocked "Repair of $file is not a single schema annotation change" "$REVIEWED_SHA"
  fi
done

additions=$(for file in "${files[@]}"; do
  jq -n --arg path "$file" --rawfile contents <(base64 -w0 <"$file") \
    '{path: $path, contents: $contents}'
done | jq -sc '.')
oid=$(jq -n --arg repo "$REPO" --arg branch "$branch" --arg head "$REVIEWED_SHA" \
  --argjson additions "$additions" '{
    query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
    variables: {input: {
      branch: {repositoryNameWithOwner: $repo, branchName: $branch},
      expectedHeadOid: $head,
      message: {headline: "chore(deps): update values schema annotations to match chart"},
      fileChanges: {additions: $additions}
    }}
  }' | gh api graphql --input - --jq '.data.createCommitOnBranch.commit.oid')

# Record the commit before dispatching, so a failed dispatch still sends the
# repaired head through the annotation check, independent review, and guard.
result committed "$oid"
gh workflow run ci.yml --repo "$REPO" --ref "$branch"
