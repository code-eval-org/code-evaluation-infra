# code-evaluation-infra
Compose, Kubernetes, monitoring, Jenkins pipeline, secret templates

## Student 5 deliverables

- `k8s/`: API, worker, frontend, sandbox-manager, PostgreSQL (CloudNativePG HA), Redis, HAProxy, NetworkPolicies, queue scaling and stale-job CronJob.
- `monitoring/`: Prometheus, Alertmanager, Grafana and exporters.
- `alerts/`: reliability, database and edge alert rules.
- `overlays/staging/` and `overlays/production/`: image-tag and replica overlays.
- `overlays/jenkins/`: production-sized deployment overlay for API, worker and sandbox-manager at public image tag `84457a9`.
- `overlays/jenkins-kind/`: same overlay sized for a single-node development cluster (kind); keeps the real NetworkPolicies.
- `scripts/deploy-jenkins.sh`: preflight-checked Jenkins deployment entrypoint (API/RBAC checks, tag selection, rollout verification).
- `scripts/create-jenkins-kubeconfig.sh`: short-lived deployer kubeconfig generator.
- `ci/jenkins-rbac.yaml`: least-privilege ServiceAccount, Role and RoleBinding for Jenkins.
- `docs/kubernetes.md`, `docs/monitoring.md`, `docs/runbook-recovery.md`, `docs/jenkins-kubernetes.md`.

Prerequisites: CloudNativePG operator and KEDA. Secrets are templates only; see `k8s/secrets.template.yaml`.
