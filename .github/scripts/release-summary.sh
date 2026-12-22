#!/usr/bin/env bash
# Evidence for the production reviewer, written to the job summary BEFORE the approval (deploy.yml,
# job "release"): what is about to ship, whether staging deployed it successfully, and how it relates
# to what production runs now (forward, same, or a rollback to an older commit).
#
#   release-summary.sh <commit-sha>     (GH_TOKEN, GITHUB_REPOSITORY; full git history checked out)
#
# Uses only git and the GitHub deployments API, so it needs no AWS credentials. The AWS evidence
# (signed provenance, the staging receipt with the signed-in check) is verified after the approval,
# by the deploy job itself, before anything changes.
#
# Fails (and so stops the run before anyone is asked to approve) when the commit is not on main or
# staging never deployed it successfully.
set -euo pipefail

tag="${1:-}"
[[ "$tag" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Give the full 40-character commit SHA, got: '$tag'"; exit 1; }
repo="${GITHUB_REPOSITORY:?}"
summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
problems=0

# Commit text comes from contributors: keep it out of the table markup.
clean() { tr -d '\r' | tr '|`<>' '/   ' | cut -c1-100; }

# last_success <environment> [<sha>]: "<sha> <log url>" of the newest successful deployment, or nothing.
last_success() {
  local env="$1" sha="${2:-}" list id state
  list=$(gh api "repos/$repo/deployments?environment=$env${sha:+&sha=$sha}&per_page=30")
  for id in $(jq -r '.[].id' <<<"$list"); do
    state=$(gh api "repos/$repo/deployments/$id/statuses?per_page=1")
    if [[ "$(jq -r '.[0].state // ""' <<<"$state")" == success ]]; then
      jq -r --argjson id "$id" '.[] | select(.id == $id) | .sha' <<<"$list" | tr '\n' ' '
      jq -r '.[0].log_url // .[0].target_url // "-"' <<<"$state"
      return 0
    fi
  done
}

{
  echo "### Production release request"
  echo
  echo "| Check | Result |"
  echo "|---|---|"
} >>"$summary"
row() { echo "| $1 | $2 |" >>"$summary"; }

if ! git cat-file -e "$tag^{commit}" 2>/dev/null; then
  row "Commit" "❌ \`$tag\` is not a commit of this repository"
  echo "::error::$tag is not a commit of this repository."
  exit 1
fi
row "Commit" "\`$tag\` · $(git log -1 --format='%s' "$tag" | clean) · $(git log -1 --format='%an, %cs' "$tag" | clean)"

if git merge-base --is-ancestor "$tag" origin/main; then
  row "On main" "✅ yes"
else
  row "On main" "❌ no: only commits on main are published and deployed"
  echo "::error::$tag is not on main."
  problems=1
fi

staging=$(last_success staging "$tag")
if [[ -n "$staging" ]]; then
  row "Staging" "✅ deployed successfully: ${staging#* }"
else
  row "Staging" "❌ no successful staging deployment of this commit"
  echo "::error::Staging never deployed $tag successfully. Promote a commit that staging deployed."
  problems=1
fi
row "Staging receipt" "checked after approval: both image digests, signed provenance, signed-in release check"

current=$(last_success production)
current="${current%% *}"
if [[ -z "$current" ]]; then
  row "Production now" "nothing deployed yet: this is the first production release"
elif [[ "$current" == "$tag" ]]; then
  row "Production now" "\`$current\`: already this commit (a re-run)"
elif git merge-base --is-ancestor "$tag" "$current" 2>/dev/null; then
  row "Production now" "⚠️ \`$current\` is NEWER: this request is a **rollback** to an older commit"
  echo "::warning title=Rollback::Production runs $current, which is newer than $tag. Approve only if a rollback is intended."
elif git merge-base --is-ancestor "$current" "$tag" 2>/dev/null; then
  row "Production now" "\`$current\` → moves forward $(git rev-list --count "$current..$tag") commit(s)"
  {
    echo
    echo "<details><summary>Commits since production</summary>"
    echo
    git log --format='- %h %s' "$current..$tag" | clean
    echo
    echo "</details>"
  } >>"$summary"
else
  row "Production now" "⚠️ \`$current\` is not an ancestor of this commit: check what is being replaced"
fi

exit "$problems"
