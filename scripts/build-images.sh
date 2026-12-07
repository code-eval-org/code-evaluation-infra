#!/usr/bin/env bash
# Build all service images, tagged with the Git SHA (never "latest").
set -euo pipefail

REGISTRY="${REGISTRY:-ghcr.io/code-eval-org}"
INFRA_DIR="${INFRA_DIR:-.}"
PLATFORM_DIR="${PLATFORM_DIR:-platform}"
FRONTEND_DIR="${FRONTEND_DIR:-frontend}"

TAG="${TAG:-$(git -C "$PLATFORM_DIR" rev-parse --short HEAD)}"
echo "Platform image tag: $TAG"

build() {
  echo "==> Building $1:$2"
  docker build -t "$REGISTRY/$1:$2" -f "$3" "$4"
}

build code-eval-api "$TAG" "$INFRA_DIR/images/api/Dockerfile" "$PLATFORM_DIR"
build code-eval-worker "$TAG" "$INFRA_DIR/images/worker/Dockerfile" "$PLATFORM_DIR"
build code-eval-sandbox-manager "$TAG" "$INFRA_DIR/images/sandbox-manager/Dockerfile" "$PLATFORM_DIR"

if [ -d "$FRONTEND_DIR/.git" ]; then
  FTAG="$(git -C "$FRONTEND_DIR" rev-parse --short HEAD)"
  build code-evaluation-frontend "$FTAG" "$INFRA_DIR/images/frontend/Dockerfile" "$FRONTEND_DIR"
else
  echo "Frontend repo not checked out: frontend image skipped"
fi

# Fixed runner image: its tag must stay the same (SANDBOX_IMAGE / allowlist).
echo "==> Building code-eval-python:3.12-slim"
docker build -t code-eval-python:3.12-slim -f "$INFRA_DIR/images/python-runner/Dockerfile" "$INFRA_DIR"

echo "PLATFORM_TAG=$TAG" > image-tags.env
echo "Done."