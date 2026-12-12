#!/usr/bin/env bash
# Run Alembic migrations and load the problem seed from Jenkins.
#
# Both steps run inside the cluster in a short-lived tool pod created from the
# API image, so the deployer never needs to read the DATABASE_URL secret. The
# seed source (code-evaluation-problems/problems) lives on the Jenkins agent and
# is streamed into the pod with tar over `kubectl exec`.
#
# Required environment:
#   KUBECONFIG    Path to the kubeconfig provided by the Jenkins credential.
# Optional environment:
#   IMAGE         Image to run (default: resolve IMAGE_TAG/build tag/deployment).
#   IMAGE_TAG     Explicit tag to run.
#   PUSH_IMAGES   "true" to use the tag pushed by this build (image-tags.env).
#   OVERLAY       Overlay being deployed (used for tag resolution only).
#   NAMESPACE     Target namespace (default: code-eval).
#   MIGRATE       "true" to run `alembic upgrade head` (default: true).
#   SEED          "true" to load problems (default: true).
#   PROBLEMS_DIR  Local problems directory (default: problems/problems).
#   SEED_PRUNE    "true" to remove test cases missing from the files.
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
REGISTRY="${REGISTRY:-ghcr.io/code-eval-org}"
DEFAULT_TAG="${DEFAULT_TAG:-84457a9}"
PROBLEMS_DIR="${PROBLEMS_DIR:-problems/problems}"
DO_MIGRATE="${MIGRATE:-true}"
DO_SEED="${SEED:-true}"
SEED_PRUNE="${SEED_PRUNE:-false}"
READY_TIMEOUT="${READY_TIMEOUT:-180s}"
RUN_ID="${BUILD_NUMBER:-$(date +%s)}"
case "${DO_MIGRATE}/${DO_SEED}" in
  true/true) POD_KIND="migrate-seed" ;;
  true/*) POD_KIND="migrate" ;;
  */true) POD_KIND="seed" ;;
  *) POD_KIND="run" ;;
esac
POD="${TOOL_POD:-codeeval-dbtool-${RUN_ID}-${POD_KIND}}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

: "${KUBECONFIG:?KUBECONFIG must point to the kubeconfig provided by Jenkins}"
command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed on the Jenkins agent"
command -v tar >/dev/null 2>&1 || die "tar is required on the Jenkins agent to copy problems"

# --- Image resolution: IMAGE > IMAGE_TAG > pushed build tag / kind build tag > current deployment > DEFAULT_TAG
IMAGE="${IMAGE:-}"
if [[ -z "$IMAGE" ]]; then
  TAG="${IMAGE_TAG:-}"
  if [[ -z "$TAG" && "${PUSH_IMAGES:-false}" == "true" && -f image-tags.env ]]; then
    TAG="$(sed -n 's/^PLATFORM_TAG=//p' image-tags.env | tail -n 1 | tr -d "\"'\r")"
  fi
  if [[ -z "$TAG" && "${OVERLAY:-}" == *jenkins-kind && -f image-tags.env ]]; then
    TAG="$(sed -n 's/^PLATFORM_TAG=//p' image-tags.env | tail -n 1 | tr -d "\"'\r")"
  fi
  if [[ -z "$TAG" ]]; then
    current_image="$(kubectl -n "$NAMESPACE" get deployment api \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
    if [[ "$current_image" == *:* ]]; then
      TAG="${current_image##*:}"
    fi
  fi
  TAG="${TAG:-$DEFAULT_TAG}"
  IMAGE="${REGISTRY}/code-eval-api:${TAG}"
fi

if [[ ! "$IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]]; then
  die "invalid image reference '$IMAGE'"
fi
log "Tool pod image: $IMAGE"

if [[ "$DO_SEED" == "true" && ! -d "$PROBLEMS_DIR" ]]; then
  die "problems directory '$PROBLEMS_DIR' not found; check out code-evaluation-problems first"
fi

cleanup() {
  kubectl -n "$NAMESPACE" delete pod "$POD" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NAMESPACE" delete pod "$POD" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true

log "Creating tool pod $POD"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
  namespace: ${NAMESPACE}
  labels:
    app: worker
    app.kubernetes.io/part-of: code-evaluation-platform
    app.kubernetes.io/component: db-tool
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 3600
  terminationGracePeriodSeconds: 1
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: dbtool
      image: ${IMAGE}
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "sleep 86400"]
      envFrom:
        - configMapRef:
            name: codeeval-config
        - secretRef:
            name: codeeval-secrets
      resources:
        requests:
          cpu: 100m
          memory: 128Mi
        limits:
          cpu: 500m
          memory: 512Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir:
        sizeLimit: 128Mi
EOF

log "Waiting for $POD to be Ready"
if ! kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$POD" --timeout="$READY_TIMEOUT"; then
  kubectl -n "$NAMESPACE" describe pod "$POD" || true
  die "pod $POD did not become Ready"
fi

if [[ "$DO_MIGRATE" == "true" ]]; then
  log "Running alembic upgrade head"
  if ! kubectl -n "$NAMESPACE" exec "$POD" -- sh -c \
    'alembic -c db/migrations/alembic.ini upgrade head && alembic -c db/migrations/alembic.ini current'; then
    kubectl -n "$NAMESPACE" logs "$POD" || true
    die "database migration failed"
  fi
fi

if [[ "$DO_SEED" == "true" ]]; then
  log "Checking that tar exists in the tool pod"
  kubectl -n "$NAMESPACE" exec "$POD" -- sh -c \
    'command -v tar >/dev/null 2>&1 && mkdir -p /tmp/problems' \
    || die "tar is not available in image $IMAGE; cannot copy the problems directory"

  log "Copying $PROBLEMS_DIR into the tool pod"
  tar -C "$PROBLEMS_DIR" -cf - . \
    | kubectl -n "$NAMESPACE" exec -i "$POD" -- sh -c 'tar -C /tmp/problems -xf -' \
    || die "failed to copy problems into the tool pod"

  seed_args=(--problems-dir /tmp/problems)
  if [[ "$SEED_PRUNE" == "true" ]]; then
    seed_args+=(--prune)
  fi

  log "Seeding problems"
  if ! kubectl -n "$NAMESPACE" exec "$POD" -- python db/seed/seed.py "${seed_args[@]}"; then
    kubectl -n "$NAMESPACE" logs "$POD" || true
    die "database seeding failed"
  fi
fi

log "Migration/seed finished"
