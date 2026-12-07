#!/usr/bin/env bash
# Create a short-lived kubeconfig for the Jenkins deployer ServiceAccount.
# The generated file contains a bearer token and must never be committed.
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
SERVICE_ACCOUNT="${SERVICE_ACCOUNT:-jenkins-deployer}"
TOKEN_DURATION="${TOKEN_DURATION:-1h}"
OUTPUT="${OUTPUT:-jenkins-kubeconfig}"
CONTEXT="${CONTEXT:-}"
VERIFY="${VERIFY:-false}"

KUBECTL="${KUBECTL:-kubectl}"
if ! command -v "$KUBECTL" >/dev/null 2>&1; then
  if command -v kubectl.exe >/dev/null 2>&1; then
    KUBECTL="kubectl.exe"
  else
    echo "kubectl is required but was not found in PATH (set KUBECTL to its path)." >&2
    exit 1
  fi
fi

context_args=()
if [[ -n "$CONTEXT" ]]; then
  context_args=(--context "$CONTEXT")
elif ! "$KUBECTL" config current-context >/dev/null 2>&1; then
  echo "No Kubernetes context is selected. Set CONTEXT or run 'kubectl config use-context'." >&2
  exit 1
fi

kc() { "$KUBECTL" ${context_args[@]+"${context_args[@]}"} "$@"; }
view() { kc config view --minify --raw -o jsonpath="$1" 2>/dev/null || true; }

server_was_set=0
if [[ -n "${SERVER:-}" ]]; then
  server_was_set=1
fi
SERVER="${SERVER:-$(view '{.clusters[0].cluster.server}')}"

CA_DATA="$(view '{.clusters[0].cluster.certificate-authority-data}')"
if [[ -z "$CA_DATA" ]]; then
  CA_FILE="$(view '{.clusters[0].cluster.certificate-authority}')"
  if [[ -n "$CA_FILE" && -f "$CA_FILE" ]]; then
    CA_DATA="$(base64 < "$CA_FILE" | tr -d '\n')"
  fi
fi

if [[ "$server_was_set" -eq 0 && "$SERVER" =~ ^https?://(127\.0\.0\.1|localhost)(:|/) ]]; then
  echo "WARNING: the selected kubeconfig points at $SERVER, which is only reachable from this machine." >&2
  echo "         If Jenkins runs elsewhere, re-run with SERVER=https://<reachable-api>:6443." >&2
fi

if ! kc -n "$NAMESPACE" get serviceaccount "$SERVICE_ACCOUNT" >/dev/null 2>&1; then
  echo "ServiceAccount $SERVICE_ACCOUNT not found in namespace $NAMESPACE. Apply ci/jenkins-rbac.yaml first." >&2
  exit 1
fi

TOKEN="$(kc -n "$NAMESPACE" create token "$SERVICE_ACCOUNT" --duration="$TOKEN_DURATION")"

if [[ -z "$SERVER" || -z "$CA_DATA" || -z "$TOKEN" ]]; then
  echo "Could not read server, CA data, or ServiceAccount token." >&2
  echo "Set SERVER explicitly if the current kubeconfig points to an unreachable address." >&2
  exit 1
fi

umask 077
cat > "$OUTPUT" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: code-eval
    cluster:
      server: $SERVER
      certificate-authority-data: $CA_DATA
users:
  - name: $SERVICE_ACCOUNT
    user:
      token: $TOKEN
contexts:
  - name: $SERVICE_ACCOUNT@code-eval
    context:
      cluster: code-eval
      user: $SERVICE_ACCOUNT
      namespace: $NAMESPACE
current-context: $SERVICE_ACCOUNT@code-eval
EOF
chmod 600 "$OUTPUT" 2>/dev/null || true

if [[ "$VERIFY" == "true" ]]; then
  if KUBECONFIG="$OUTPUT" "$KUBECTL" auth can-i get deployments -n "$NAMESPACE" >/dev/null 2>&1; then
    echo "Verified the generated kubeconfig can read deployments in $NAMESPACE."
  else
    echo "WARNING: could not verify the generated kubeconfig against the API server." >&2
    echo "         Check API reachability from this machine and the SERVER/CA settings." >&2
  fi
fi

echo "Wrote $OUTPUT (token expires in $TOKEN_DURATION)."
echo "Upload it to Jenkins as a Secret file credential with ID 'jenkins-kubeconfig'."
echo "Rotate it before the token expires; the deploy stage fails fast once the token is rejected."
