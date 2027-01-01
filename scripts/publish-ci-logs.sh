#!/bin/bash
# Pushes ci-logs/ to the `ci-logs` branch under <name>/ so failures can be read with plain git.
set -euo pipefail
name="$1"
[[ -d ci-logs ]] || exit 0
tmp=$(mktemp -d)
git config --global user.name "minirun-ci"
git config --global user.email "ci@users.noreply.github.com"

publish() {
  local wt="$1"
  if git fetch --depth 1 origin ci-logs 2>/dev/null; then
    git worktree add "$wt" FETCH_HEAD --detach || return 1
  else
    git worktree add --detach "$wt" || return 1
    (cd "$wt" && git checkout --orphan "ci-logs-new-$RANDOM" && git rm -rfq . ) || return 1
  fi
  mkdir -p "$wt/$name"
  cp -R ci-logs/. "$wt/$name/"
  git -C "$wt" add -A
  git -C "$wt" diff --cached --quiet && return 0
  git -C "$wt" commit -qm "CI logs for $name" || return 1
  git -C "$wt" push -q origin HEAD:refs/heads/ci-logs
}

# CI's jobs run in parallel, so another one may push first: start again from the new tip.
for attempt in 1 2 3 4 5; do
  publish "$tmp/wt$attempt" && exit 0
  sleep $((attempt * 2))
done
echo "Couldn't push to the ci-logs branch." >&2
exit 1
