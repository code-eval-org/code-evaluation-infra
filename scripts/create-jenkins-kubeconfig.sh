#!/usr/bin/env bash
# Create a short-lived kubeconfig for the Jenkins deployer ServiceAccount.
# The generated file contains a bearer token and must never be committed.
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
SERVICE_ACCOUNT="${SERVICE_ACCOUNT:-jenkins-deployer}"
TOKEN_DURATION="${TOKEN_DURATION:-1h}"
OUTPUT="${OUTPUT:-jenkins-kubeconfig}"

SERVER="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
CA_DATA="$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
TOKEN="$(kubectl -n "$NAMESPACE" create token "$SERVICE_ACCOUNT" --duration="$TOKEN_DURATION")"

if [[ -z "$SERVER" || -z "$CA_DATA" || -z "$TOKEN" ]]; then
  echo "Could not read server, CA data, or ServiceAccount token" >&2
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

echo "Wrote $OUTPUT (token expires in $TOKEN_DURATION)."
echo "Upload it to Jenkins as a Secret file credential with ID 'jenkins-kubeconfig'."
