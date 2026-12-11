#!/usr/bin/env bash
# Deploy the application overlay to Kubernetes from Jenkins.
#
# Required environment:
#   KUBECONFIG   Path to the kubeconfig file provided by the Jenkins credential.
# Optional environment:
#   IMAGE_TAG    Explicit image tag to deploy.
#   PUSH_IMAGES  "true" to deploy the tag that was just built and pushed.
#   NAMESPACE    Target namespace (default: code-eval).
#   OVERLAY      Kustomize overlay (default: overlays/jenkins).
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
OVERLAY="${OVERLAY:-overlays/jenkins}"
DEFAULT_TAG="${DEFAULT_TAG:-84457a9}"
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-15s}"
DB_WAIT_TIMEOUT="${DB_WAIT_TIMEOUT:-600s}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-300s}"
DEPLOY_MARKER="${DEPLOY_MARKER:-.deploy-applied}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

: "${KUBECONFIG:?KUBECONFIG must point to the kubeconfig provided by Jenkins}"

command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed on the Jenkins agent"

# --- Tag resolution: IMAGE_TAG > PLATFORM_TAG (if PUSH_IMAGES=true) > DEFAULT_TAG
DEPLOY_TAG="${IMAGE_TAG:-}"
if [[ -z "$DEPLOY_TAG" && "${PUSH_IMAGES:-false}" == "true" ]]; then
  [[ -f image-tags.env ]] || die "PUSH_IMAGES=true but image-tags.env is missing; the build stage must produce it"
  DEPLOY_TAG="$(sed -n 's/^PLATFORM_TAG=//p' image-tags.env | tail -n 1 | tr -d "\"'\r")"
  [[ -n "$DEPLOY_TAG" ]] || die "PLATFORM_TAG is empty or missing in image-tags.env"
fi
if [[ -z "$DEPLOY_TAG" && "${PUSH_IMAGES:-false}" != "true" && "$OVERLAY" == *jenkins-kind && -f image-tags.env ]]; then
  DEPLOY_TAG="$(sed -n 's/^PLATFORM_TAG=//p' image-tags.env | tail -n 1 | tr -d "\"'\r")"
fi
DEPLOY_TAG="${DEPLOY_TAG:-$DEFAULT_TAG}"

if [[ ! "$DEPLOY_TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  die "invalid image tag '$DEPLOY_TAG' (allowed: letters, digits, '_', '.', '-', max 128 chars)"
fi
log "Image tag to deploy: $DEPLOY_TAG"

log "kubectl client version"
kubectl version --client

log "Checking Kubernetes API reachability"
if ! kubectl get --raw /readyz --request-timeout="$REQUEST_TIMEOUT" >/dev/null 2>&1; then
  die "cannot reach or authenticate to the Kubernetes API; check the server address and network path from the agent, and whether the token in the jenkins-kubeconfig credential has expired"
fi

log "Checking authentication"
auth_out="$(kubectl auth can-i get deployments.apps -n "$NAMESPACE" --request-timeout="$REQUEST_TIMEOUT" 2>&1 || true)"
if [[ "$auth_out" == *"Unauthorized"* || "$auth_out" == *"must be logged in"* ]]; then
  die "authentication failed; the token in the jenkins-kubeconfig credential is probably expired"
fi

log "Checking deployer ServiceAccount"
kubectl -n "$NAMESPACE" get serviceaccount jenkins-deployer \
  --request-timeout="$REQUEST_TIMEOUT" >/dev/null \
  || die "ServiceAccount jenkins-deployer is missing in namespace $NAMESPACE; apply ci/jenkins-rbac.yaml first"

log "Checking RBAC permissions"
for check in \
  "get deployments.apps" \
  "create deployments.apps" \
  "create configmaps" \
  "create services" \
  "create serviceaccounts" \
  "create persistentvolumeclaims" \
  "create networkpolicies.networking.k8s.io" \
  "create poddisruptionbudgets.policy" \
  "create horizontalpodautoscalers.autoscaling" \
  "create cronjobs.batch" \
  "create scaledobjects.keda.sh" \
  "get clusters.postgresql.cnpg.io"; do
  # shellcheck disable=SC2086
  allowed="$(kubectl auth can-i $check -n "$NAMESPACE" --request-timeout="$REQUEST_TIMEOUT" 2>&1 || true)"
  if [[ "$allowed" != "yes" ]]; then
    if [[ "$allowed" == *"doesn't have a resource type"* || "$allowed" == *"could not find the requested resource"* ]]; then
      die "required API is not installed on the cluster (CloudNativePG and KEDA must be deployed): $check"
    fi
    die "missing permission: cannot $check in $NAMESPACE ($allowed)"
  fi
done

log "Rendering $OVERLAY"
manifest="$(kubectl kustomize "$OVERLAY")" || die "kustomize rendering failed for $OVERLAY"

if [[ "$DEPLOY_TAG" != "$DEFAULT_TAG" ]]; then
  manifest="$(printf '%s\n' "$manifest" | sed -E \
    "s#(ghcr\.io/code-eval-org/code-eval-(api|worker|sandbox-manager)):${DEFAULT_TAG}#\1:${DEPLOY_TAG}#g")"
fi

for image in code-eval-api code-eval-worker code-eval-sandbox-manager; do
  grep -qF -- "ghcr.io/code-eval-org/${image}:${DEPLOY_TAG}" <<<"$manifest" \
    || die "rendered manifest does not reference ${image}:${DEPLOY_TAG}"
done

log "Applying $OVERLAY"
rm -f "$DEPLOY_MARKER"
printf '%s\n' "$manifest" | kubectl apply -f - --request-timeout="$REQUEST_TIMEOUT"
# Marker consumed by the Jenkins post { failure } block: only roll back when a
# manifest was actually applied by this run.
: > "$DEPLOY_MARKER"

log "Waiting for CloudNativePG cluster codeeval-db to be Ready"
kubectl -n "$NAMESPACE" wait --for=condition=Ready \
  cluster.postgresql.cnpg.io/codeeval-db --timeout="$DB_WAIT_TIMEOUT" \
  || die "CloudNativePG cluster codeeval-db did not become Ready; check database pods and operator logs"

failed_rollouts=()
for deployment in redis api worker sandbox-manager; do
  log "Waiting for rollout: deployment/$deployment"
  if ! kubectl -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout="$ROLLOUT_TIMEOUT"; then
    failed_rollouts+=("$deployment")
  fi
done

log "Deployment summary"
kubectl -n "$NAMESPACE" get deployment api worker sandbox-manager redis || true
kubectl -n "$NAMESPACE" get pods -o wide || true
kubectl -n "$NAMESPACE" get pvc || true
kubectl -n "$NAMESPACE" get deployment api worker sandbox-manager redis \
  -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.spec.template.spec.containers[0].image}{"\n"}{end}' || true

if (( ${#failed_rollouts[@]} > 0 )); then
  die "rollout failed for: ${failed_rollouts[*]}; inspect the summary above and the Jenkins failure diagnostics"
fi

log "Deployment finished successfully"
