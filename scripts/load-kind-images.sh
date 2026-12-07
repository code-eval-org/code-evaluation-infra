#!/usr/bin/env bash
# Load locally built service images into the kind node's containerd.
#
# Used by the Jenkins pipeline for overlays/jenkins-kind when images are not
# pushed to a registry: the images are built on the Docker daemon that Jenkins
# uses, then imported into the kind node so pods can start without GHCR.
set -euo pipefail

REGISTRY="${REGISTRY:-ghcr.io/code-eval-org}"
NODE="${KIND_NODE:-codeeval-control-plane}"
TAG="${TAG:-}"

if [[ -z "$TAG" ]]; then
  [[ -f image-tags.env ]] || {
    echo "ERROR: TAG is not set and image-tags.env is missing (run build-images.sh first)" >&2
    exit 1
  }
  # shellcheck disable=SC1091
  source image-tags.env
  TAG="${PLATFORM_TAG:?PLATFORM_TAG missing in image-tags.env}"
fi

echo "==> Loading images with tag $TAG into kind node $NODE"
for name in code-eval-api code-eval-worker code-eval-sandbox-manager; do
  ref="$REGISTRY/$name:$TAG"
  echo "==> $ref"
  docker save "$ref" | docker exec -i "$NODE" ctr --namespace k8s.io images import -
done
echo "Loaded tag $TAG into $NODE"
