#!/usr/bin/env bash
# Refuse to deploy an image this repository's CI did not build and publish.
#
#   .github/scripts/verify-image-provenance.sh <commit-sha>
#
# For each component, resolves the ECR tag <commit-sha> to its immutable manifest digest ONCE, then
# verifies the signed SLSA build provenance for that digest (see verify_image_provenance in
# lib/ecr.sh): valid Sigstore signature, this repository, signer _publish.yml, refs/heads/main,
# exactly <commit-sha>, and the ECR repository as the attestation subject. An image pushed any other
# way (a laptop, another repository, another commit's run) has no such attestation and is refused.
#
# Writes <component>-digest=sha256:… to $GITHUB_OUTPUT. The deployment uses these digests, so ECS
# runs exactly the bytes that were verified, independent of tag resolution.
#
# Needs AWS credentials, AWS_REGION, GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail
shopt -s inherit_errexit

# shellcheck source=.github/scripts/lib/ecr.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ecr.sh"

tag="${1:?usage: $0 <commit-sha>}"
[[ "$tag" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Image tag must be a full 40-character commit SHA, got: $tag"; exit 1; }
: "${AWS_REGION:?AWS_REGION must be set}" "${GH_TOKEN:?GH_TOKEN must be set}" "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

account=$(aws sts get-caller-identity --query Account --output text)
registry="$account.dkr.ecr.$AWS_REGION.amazonaws.com"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
output="${GITHUB_OUTPUT:-/dev/null}"

# gh reads the image manifest from the registry with Docker's credentials.
aws ecr get-login-password | docker login --username AWS --password-stdin "$registry" >/dev/null

{
  echo "### Image provenance"
  echo
  echo "| Repository | Tag | Digest | Result |"
  echo "|---|---|---|---|"
} >>"$summary"

for component in backend frontend; do
  repo="cloudforge-$component"
  rc=0
  digest=$(ecr_image_digest "$repo" "$tag") || rc=$?
  if [[ "$rc" -eq 3 ]]; then
    echo "::error title=Image not in ECR::$repo:$tag does not exist. Only commits published by CI on main can be deployed."
    exit 1
  elif [[ "$rc" -ne 0 ]]; then
    exit 1
  fi

  verify_image_provenance "$registry" "$component" "$digest" "$tag" || exit 1

  echo "✅ $repo:$tag → $digest: provenance verified ($GITHUB_REPOSITORY, _publish.yml, refs/heads/main, $tag)"
  echo "| $repo | \`$tag\` | \`$digest\` | ✅ provenance verified |" >>"$summary"
  echo "$component-digest=$digest" >>"$output"
done
