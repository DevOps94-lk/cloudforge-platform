# shellcheck shell=bash
# Shared helpers for the ECR and provenance scripts. Source this file; don't run it.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/ecr.sh"
#
# Every function reports failures as GitHub Actions ::error:: annotations on stderr and returns
# non-zero. Nothing here prints credentials: AWS and gh error text never contains them.

# ecr_image_digest <repository> <tag>
#   Prints the image's manifest digest (sha256:…), the one ECS pulls.
#   Returns 0 when found, 3 when the tag does not exist, 1 on any other failure (repository missing,
#   access denied, network, invalid answer). "Not found" is only ever concluded from
#   ImageNotFoundException, never from an arbitrary failure.
ecr_image_digest() {
  local repo="$1" tag="$2" out err
  err=$(mktemp)
  if out=$(aws ecr describe-images --repository-name "$repo" --image-ids imageTag="$tag" \
      --query 'imageDetails[0].imageDigest' --output text 2>"$err"); then
    rm -f "$err"
    if [[ ! "$out" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "::error title=Invalid image digest::ECR returned '$out' for $repo:$tag" >&2
      return 1
    fi
    printf '%s\n' "$out"
    return 0
  fi
  if grep -q 'ImageNotFoundException' "$err"; then
    rm -f "$err"
    return 3
  fi
  echo "::error title=ECR request failed::describe-images $repo:$tag failed: $(tr '\n' ' ' <"$err")" >&2
  rm -f "$err"
  return 1
}

# ecr_image_ids <repository> <digest>
#   Prints every digest that identifies the image stored under <digest>, one per line: the manifest
#   digest itself, the platform manifests of an image index, and their config digests. A local
#   image ID (`docker image inspect --format '{{.Id}}'`) is one of these: the config digest with
#   Docker's classic image store, the manifest or index digest with the containerd image store.
ecr_image_ids() {
  local repo="$1" digest="$2" manifest child
  manifest=$(ecr_manifest "$repo" "$digest") || return 1
  printf '%s\n' "$digest"
  jq -r '.config.digest // empty' <<<"$manifest"
  # An image index (containerd image store): follow its platform manifests, not attestation ones.
  while IFS= read -r child; do
    [[ -n "$child" ]] || continue
    printf '%s\n' "$child"
    ecr_manifest "$repo" "$child" | jq -r '.config.digest // empty' || return 1
  done < <(jq -r '.manifests[]? | select((.platform.os // "") != "unknown") | .digest' <<<"$manifest")
}

# ecr_manifest <repository> <digest>: prints the raw manifest JSON.
ecr_manifest() {
  local repo="$1" digest="$2" out
  if ! out=$(aws ecr batch-get-image --repository-name "$repo" --image-ids imageDigest="$digest" \
      --accepted-media-types \
        application/vnd.oci.image.index.v1+json \
        application/vnd.oci.image.manifest.v1+json \
        application/vnd.docker.distribution.manifest.list.v2+json \
        application/vnd.docker.distribution.manifest.v2+json \
      --query 'images[0].imageManifest' --output text); then
    echo "::error title=ECR request failed::batch-get-image $repo@$digest failed" >&2
    return 1
  fi
  if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$out"; then
    echo "::error title=Invalid manifest::ECR returned no manifest for $repo@$digest" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

# verify_image_provenance <registry> <component> <digest> <commit-sha>
#   Succeeds only when the image <registry>/cloudforge-<component>@<digest> has a SLSA build
#   provenance attestation that
#     - has a valid Sigstore signature from GitHub Actions on a GitHub-hosted runner,
#     - was signed by this repository's _publish.yml (the reusable workflow is the signer),
#     - for a run on refs/heads/main at exactly <commit-sha>,
#     - and names this ECR repository and this digest as its subject.
#   gh checks the first three and selects attestations by digest; the subject name is checked here,
#   so an attestation made for another image can't be reused for this one.
#   Needs GH_TOKEN, GITHUB_REPOSITORY and a docker login to <registry>.
verify_image_provenance() {
  local registry="$1" component="$2" digest="$3" sha="$4"
  local repo="cloudforge-$component" result
  if ! result=$(gh attestation verify "oci://$registry/$repo@$digest" \
      --repo "$GITHUB_REPOSITORY" \
      --signer-workflow "$GITHUB_REPOSITORY/.github/workflows/_publish.yml" \
      --source-ref refs/heads/main \
      --source-digest "$sha" \
      --deny-self-hosted-runners \
      --format json); then
    echo "::error title=Unverified image::$repo@$digest has no valid build provenance from $GITHUB_REPOSITORY _publish.yml for main at $sha." >&2
    return 1
  fi
  if ! jq -e --arg name "$repo" --arg hex "${digest#sha256:}" \
      '[.[].verificationResult.statement.subject[]? | select(.name == $name and .digest.sha256 == $hex)] | length > 0' \
      >/dev/null <<<"$result"; then
    echo "::error title=Unverified image::The provenance for $repo@$digest does not name $repo as its subject." >&2
    return 1
  fi
}
