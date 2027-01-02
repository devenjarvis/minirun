#!/bin/bash
# Says whether CI already passed on exactly what a push to main holds, in the pull request it came
# from. Then main's macOS jobs would only repeat it, and GitHub's macOS runners are often scarce.
#   scripts/ci-already-tested.sh COMMIT    prints why, and adds skip=true or skip=false to $GITHUB_OUTPUT
# Needs gh. Anything it can't make sure of means no: then everything runs, as always.
set -uo pipefail
commit="$1"
repo="${GITHUB_REPOSITORY:-devenjarvis/minirun}"
answer() {
  echo "$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "skip=$1" >> "$GITHUB_OUTPUT"; fi
  exit 0
}

pull=$(gh api "repos/$repo/commits/$commit/pulls" --jq "[.[] | select(.merge_commit_sha == \"$commit\" and .merged_at != null)][0] | select(. != null) | \"\(.number) \(.head.sha)\"") || answer false "Couldn't look up the pull request."
read -r number head <<< "$pull"
[[ -n "${head:-}" ]] || answer false "$commit isn't a merged pull request."

# The files themselves, not the commits: a squash makes a new commit. They differ when main had moved on.
tree() { gh api "repos/$repo/git/commits/$1" --jq .tree.sha; }
merged=$(tree "$commit") && tested=$(tree "$head") || answer false "Couldn't compare the files."
[[ -n "$merged" && "$merged" == "$tested" ]] || answer false "main isn't the same as what #$number tested."

passed=$(gh api "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$head&event=pull_request" --jq '[.workflow_runs[] | select(.conclusion == "success")] | length') || answer false "Couldn't look up #$number's checks."
[[ "$passed" -gt 0 ]] || answer false "#$number's checks didn't all pass."

# A pull request can't save caches for others, only main can. So when it changed what's in them, main has to run.
files=$(gh api "repos/$repo/pulls/$number/files?per_page=100" --jq '.[].filename') || answer false "Couldn't look up what #$number changed."
if [[ $(wc -l <<< "$files") -ge 100 ]] || grep -qxE 'scripts/(build-frameworks|sim-template)\.sh|\.github/workflows/ci\.yml' <<< "$files"; then
  answer false "#$number may have changed what main caches for everyone."
fi
answer true "#$number tested exactly this, and passed."
