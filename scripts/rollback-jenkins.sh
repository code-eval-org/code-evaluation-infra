#!/usr/bin/env bash
# Roll the platform deployments back to their previous ReplicaSet.
#
# Used by the Jenkins pipeline when a deployment fails (post { failure }) or
# when the ROLLBACK build parameter is set. Kubernetes keeps the previous
# ReplicaSet, so `kubectl rollout undo` restores the image and pod template.
#
# Required environment:
#   KUBECONFIG       Path to the kubeconfig provided by Jenkins.
# Optional environment:
#   NAMESPACE        Target namespace (default: code-eval).
#   DEPLOYMENTS      Space-separated deployments to roll back
#                    (default: "api worker sandbox-manager redis").
#   ROLLOUT_TIMEOUT  Wait per deployment (default: 300s).
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
DEPLOYMENTS="${DEPLOYMENTS:-api worker sandbox-manager redis}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-300s}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

: "${KUBECONFIG:?KUBECONFIG must point to the kubeconfig provided by Jenkins}"
command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed on the Jenkins agent"

read -r -a deployments <<< "$DEPLOYMENTS"

log "Current images"
kubectl -n "$NAMESPACE" get deployment "${deployments[@]}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.spec.template.spec.containers[0].image}{"\n"}{end}' \
  2>/dev/null || true

rolled_back=0
for deployment in "${deployments[@]}"; do
  if ! kubectl -n "$NAMESPACE" get deployment "$deployment" >/dev/null 2>&1; then
    log "deployment/$deployment does not exist; skipping"
    continue
  fi

  if ! kubectl -n "$NAMESPACE" rollout undo "deployment/$deployment"; then
    log "no previous revision for deployment/$deployment; skipping"
    continue
  fi

  log "Waiting for deployment/$deployment rollback"
  kubectl -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout="$ROLLOUT_TIMEOUT" \
    || die "rollback of deployment/$deployment did not complete"
  rolled_back=$((rolled_back + 1))
done

if (( rolled_back == 0 )); then
  die "nothing was rolled back (no previous revisions found)"
fi

log "Rolled back $rolled_back deployment(s)"
log "Images after rollback"
kubectl -n "$NAMESPACE" get deployment "${deployments[@]}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.spec.template.spec.containers[0].image}{"\n"}{end}' \
  || true
