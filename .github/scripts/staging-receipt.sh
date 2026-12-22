#!/usr/bin/env bash
# A receipt is created only after both verified images passed staging's release check with the
# signed-in smoke-test user (deploy.yml), and production deploys only a pair with a receipt.
#
#   staging-receipt.sh record|check     (IMAGE_TAG, BACKEND, FRONTEND from the verified images)
#
# The value ends in "signed-in". Receipts written before staging required the signed-in check lack it,
# so they no longer qualify: deploy that commit to staging again (with the smoke-test user) instead.
set -euo pipefail
[[ "$IMAGE_TAG" =~ ^[0-9a-f]{40}$ && "$BACKEND" =~ ^sha256:[0-9a-f]{64}$ && "$FRONTEND" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "::error::Invalid release coordinates"; exit 1
}
name="/cloudforge/staging/releases/$IMAGE_TAG"
pair="$BACKEND $FRONTEND signed-in"
case "${1:-}" in
  record)
    # The default is create-only. If another attempt already wrote it, require exact equality.
    if aws ssm put-parameter --name "$name" --type String --value "$pair" >/dev/null; then exit 0; fi ;;
  check) ;;
  *) echo "usage: $0 record|check" >&2; exit 2 ;;
esac
actual=$(aws ssm get-parameter --name "$name" --query Parameter.Value --output text)
if [[ "$actual" == "$BACKEND $FRONTEND" ]]; then
  echo "::error::The staging receipt for $IMAGE_TAG predates the signed-in release check. Deploy a newer commit to staging with the smoke-test user and promote that one."
  exit 1
fi
if [[ "$actual" != "$pair" ]]; then
  echo "::error::Staging receipt for $IMAGE_TAG differs from the verified backend/frontend digests"
  exit 1
fi
