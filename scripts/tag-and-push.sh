#!/usr/bin/env bash
# Push the SHA-tagged images to GHCR. 
set -euo pipefail

REGISTRY="${REGISTRY:-ghcr.io/code-eval-org}"
: "${GHCR_USER:?GHCR_USER is not set}"
: "${GHCR_TOKEN:?GHCR_TOKEN is not set}"

# image-tags.env is written by build-images.sh
source image-tags.env
: "${PLATFORM_TAG:?PLATFORM_TAG missing in image-tags.env}"

echo "$GHCR_TOKEN" | docker login ghcr.io -u "$GHCR_USER" --password-stdin
trap 'docker logout ghcr.io >/dev/null 2>&1 || true' EXIT

for image in code-eval-api code-eval-worker code-eval-sandbox-manager; do
  echo "==> Pushing $REGISTRY/$image:$PLATFORM_TAG"
  docker push "$REGISTRY/$image:$PLATFORM_TAG"
done

echo "Pushed tag $PLATFORM_TAG"