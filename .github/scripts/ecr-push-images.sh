#!/usr/bin/env bash
# Publish one commit's tested images to ECR: build once, never rebuild.
#
#   .github/scripts/ecr-push-images.sh <commit-sha> <image-artifact-dir>
#
# Runs in _publish.yml, after every CI check of the commit passed. For each component:
#
#   tag not in ECR yet   load the `docker save` tar that _images.yml built, scanned and smoke-tested
#                        (download-artifact has already checked the artifact's digest), check that it
#                        is this commit's build, push it as cloudforge-<component>:<commit-sha>, then
#                        check that the registry's manifest is exactly the loaded image. Its digest is
#                        written to $RUNNER_TEMP/image-digests.txt for the attestation step.
#   existing tag         reuse a verified image, or independently push this run's artifact under a
#                        retry tag and require the identical top-level digest before signing.
#
# image-digests.txt uses the `sha256sum` format that actions/attest's subject-checksums expects
# ("<hex>  <name>"). Subject names leave out the registry host, so the AWS account ID is not
# published in the public transparency log; verification checks the name (lib/ecr.sh).
#
# Needs AWS credentials (the GitHub OIDC deploy role), AWS_REGION, GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail
shopt -s inherit_errexit # functions called in $(…) stop at the first failing command too

# shellcheck source=.github/scripts/lib/ecr.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ecr.sh"

tag="${1:?usage: $0 <commit-sha> <image-artifact-dir>}"
artifact_dir="${2:?usage: $0 <commit-sha> <image-artifact-dir>}"
[[ "$tag" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Image tag must be a full 40-character commit SHA, got: $tag"; exit 1; }
: "${AWS_REGION:?AWS_REGION must be set}" "${GH_TOKEN:?GH_TOKEN must be set}" "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

account=$(aws sts get-caller-identity --query Account --output text)
registry="$account.dkr.ecr.$AWS_REGION.amazonaws.com"
digests="${RUNNER_TEMP:-/tmp}/image-digests.txt"
: >"$digests"

aws ecr get-login-password | docker login --username AWS --password-stdin "$registry" >/dev/null

# push_tested_image <component>: prints the pushed manifest digest.
push_tested_image() {
  local component="$1" repo="cloudforge-$1" push_tag="${2:-$tag}" tar local_ref revision image_id digest
  tar="$artifact_dir/$component-image-$tag/image.tar"
  local_ref="$repo:ci-$tag"
  [[ -f "$tar" ]] || { echo "::error title=Missing image artifact::$tar not found. The images job must upload it for pushes to main." >&2; return 1; }

  docker load -i "$tar" >&2 || { echo "::error title=docker load failed::Could not load $tar" >&2; return 1; }
  image_id=$(docker image inspect --format '{{.Id}}' "$local_ref" 2>/dev/null) \
    || { echo "::error title=Wrong image artifact::$tar does not contain $local_ref" >&2; return 1; }
  # The build stamps the commit into the image (OCI revision label). A mismatch means the artifact
  # belongs to another commit.
  revision=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$local_ref")
  [[ "$revision" == "$tag" ]] \
    || { echo "::error title=Wrong image artifact::$local_ref was built from '$revision', not $tag" >&2; return 1; }

  docker tag "$local_ref" "$registry/$repo:$push_tag" || return 1
  docker push "$registry/$repo:$push_tag" >&2 || { echo "::error title=docker push failed::Could not push $repo:$push_tag" >&2; return 1; }

  digest=$(ecr_image_digest "$repo" "$push_tag") || return 1
  # Bind the registry digest to the tested image: the image ID of what was loaded must be one of the
  # digests that identify the pushed manifest (its config, or the manifest/index itself).
  if ! ecr_image_ids "$repo" "$digest" | grep -qxF "$image_id"; then
    echo "::error title=Pushed image differs::$repo@$digest is not the tested image $image_id" >&2
    return 1
  fi
  printf '%s\n' "$digest"
}

for component in backend frontend; do
  repo="cloudforge-$component"
  rc=0
  digest=$(ecr_image_digest "$repo" "$tag") || rc=$?
  case "$rc" in
    0)
      if verify_image_provenance "$registry" "$component" "$digest" "$tag"; then
        echo "$repo:$tag is already in ECR with valid provenance (re-run): reusing $digest"
        continue
      fi
      # Independently push the trusted artifact under a fresh immutable tag. Only
      # the identical top-level manifest (including every layer/platform) may be signed.
      echo "Checking unverified existing image against the CI artifact"
      candidate="retry-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-$RANDOM"
      tested=$(push_tested_image "$component" "$candidate") || {
        echo "::error title=Unverified existing image::Could not establish artifact identity for $repo:$tag"
        exit 1
      }
      if [[ "$tested" != "$digest" ]]; then
        echo "::error title=Unverified existing image::$repo:$tag differs from the tested manifest"
        exit 1
      fi
      echo "${digest#sha256:}  $repo" >>"$digests"
      ;;
    3)
      digest=$(push_tested_image "$component")
      echo "${digest#sha256:}  $repo" >>"$digests"
      echo "$repo:$tag pushed → $digest"
      ;;
    *)
      exit 1
      ;;
  esac
done

# Tell the workflow whether there is anything new to attest.
if [[ -s "$digests" ]]; then
  echo "attest=true" >>"${GITHUB_OUTPUT:-/dev/null}"
else
  echo "attest=false" >>"${GITHUB_OUTPUT:-/dev/null}"
fi
