# Jenkins to Kubernetes deployment

## Existing Jenkins pipeline

`ci/Jenkinsfile` is the pipeline maintained by Student 4. It already:

- checks out `code-evaluation-platform`, `code-evaluation-problems` and
  `code-evaluation-frontend`;
- runs frontend `npm ci`, `npm run typecheck` and `npm run build` in `node:20-alpine`;
- runs backend, sandbox-manager, database and seed tests in Docker containers;
- builds `ghcr.io/code-eval-org/code-eval-api`, `code-eval-worker` and
  `code-eval-sandbox-manager` with the platform Git SHA;
- optionally pushes those images with `scripts/tag-and-push.sh` using the
  existing `ghcr-token` Jenkins credential;
- runs Alembic migrations before the rollout (`scripts/migrate-and-seed.sh`);
- deploys the overlay and waits for the rollouts (`scripts/deploy-jenkins.sh`);
- loads the problems into PostgreSQL (`scripts/migrate-and-seed.sh`);
- runs a post-deployment smoke test (`scripts/smoke-test.sh`);
- rolls back to the previous ReplicaSet when the Deploy stage fails
  (`scripts/rollback-jenkins.sh`, `ROLLBACK_ON_FAILURE=true`).

The platform tag for this delivery is `84457a9`. GHCR packages for the three
platform services are public, so the Kubernetes manifests do not use
`imagePullSecrets`.

Verify the public packages before deployment:

```bash
for image in code-eval-api code-eval-worker code-eval-sandbox-manager; do
  docker manifest inspect "ghcr.io/code-eval-org/$image:84457a9" >/dev/null
done
```

A `401` or `403` means the package is missing or still private; publish it or
change its visibility to public. The pipeline deliberately has no registry pull
secret.

The pipeline typechecks and builds the frontend, but it does not build or push a
frontend image. The deployed frontend image is pre-provisioned by the cluster
administrator and is not modified by the Jenkins deployment.

## Deployment overlay

`overlays/jenkins` applies the namespace-scoped platform workloads in
`code-eval` and pins the API, worker and sandbox-manager images to `84457a9`:

```bash
kubectl kustomize overlays/jenkins | grep 'image:'
```

`overlays/jenkins-kind` reuses that overlay but runs one replica of each workload
with smaller CPU requests, so it fits a single-node development cluster such as
kind. It keeps the same pinned images and the real NetworkPolicies. The pipeline
selects the overlay with the `K8S_OVERLAY` build parameter (default
`overlays/jenkins-kind`); pass `overlays/jenkins` for a production-sized
cluster.

The pinned tag is only the default. When `PUSH_IMAGES` and `DEPLOY_TO_K8S` are
both enabled, `scripts/deploy-jenkins.sh` deploys the immutable platform Git SHA
that the same build produced (`image-tags.env`). Set the `IMAGE_TAG` build
parameter to deploy an explicit tag instead. The three image tags are rewritten
in the rendered manifest only; `overlays/jenkins/kustomization.yaml` keeps its
pinned default so a standalone deploy remains reproducible.

The overlay intentionally excludes `k8s/namespace.yaml`, `k8s/database.yaml`,
`k8s/frontend.yaml`, `k8s/haproxy.yaml`, `monitoring/` and the cluster-scoped
`ClusterRole`/`ClusterRoleBinding` resources. The namespace, CloudNativePG
operator and `codeeval-db` cluster, KEDA, HAProxy, frontend, monitoring stack
and Secrets must already be prepared by the cluster administrator. Jenkins does
not create or modify the CNPG cluster, frontend or HAProxy workloads, and does
not manage or read Secrets.

## ServiceAccount and RBAC

Apply the namespace-scoped deployer identity once with a cluster administrator:

```bash
kubectl apply -f ci/jenkins-rbac.yaml
```

This creates:

- `ServiceAccount/jenkins-deployer`
- `Role/jenkins-deployer-role`
- `RoleBinding/jenkins-deployer-binding`

The Role only allows the resources used by the Jenkins overlays: ConfigMaps,
Services, ServiceAccounts, the Redis PVC, Deployments, HPAs, PDBs,
NetworkPolicies, CronJobs, KEDA ScaledObjects and read-only access to
CloudNativePG Clusters for the readiness wait. It also has read-only access to
Pods, Pod logs, Endpoints, Events and ReplicaSets for rollout and failure
diagnostics, plus create/delete on Pods and create on `pods/exec` for the
short-lived migration/seed tool pod and the smoke test. It has no cluster-scoped
permissions and no access to Secrets.

Verify the effective permissions:

```bash
kubectl auth can-i create deployments -n code-eval \
  --as=system:serviceaccount:code-eval:jenkins-deployer
kubectl auth can-i get clusters.postgresql.cnpg.io -n code-eval \
  --as=system:serviceaccount:code-eval:jenkins-deployer
kubectl auth can-i patch clusters.postgresql.cnpg.io -n code-eval \
  --as=system:serviceaccount:code-eval:jenkins-deployer
kubectl auth can-i create clusterroles \
  --as=system:serviceaccount:code-eval:jenkins-deployer
```

The third command must return `no`; the fourth must return `no`.

## Jenkins Kubernetes credential

Jenkins uses the existing `jenkins-kubeconfig` Secret file credential. Generate
a short-lived token and a kubeconfig without committing the token:

```bash
bash scripts/create-jenkins-kubeconfig.sh
# If Jenkins cannot reach the server from your local kubeconfig (e.g. kind localhost),
# override it:
# SERVER=https://<kubernetes-api>:6443 bash scripts/create-jenkins-kubeconfig.sh
# Select a non-current context:
# CONTEXT=kind-codeeval bash scripts/create-jenkins-kubeconfig.sh
# Verify the generated credential from this machine:
# VERIFY=true bash scripts/create-jenkins-kubeconfig.sh
```

The script refuses to run when no context is selected, warns when the resolved
API server is loopback-only (Jenkins will normally not be able to reach it), and
writes the file with `0600` permissions. It never prints the token.

In Jenkins, create a **Secret file** credential with ID `jenkins-kubeconfig`
and upload the generated `jenkins-kubeconfig` file. Restrict access to that
credential to the pipeline. Delete the local generated file after uploading.

The token defaults to one hour. For a durable Jenkins installation, rotate the
file credential from a secured administrative job before expiry. An expired
token makes `kubectl get --raw /readyz` return `401 Unauthorized`; the deploy stage
fails immediately with an explicit message. If Jenkins runs inside the cluster,
prefer its Kubernetes plugin ServiceAccount token instead of a long-lived
kubeconfig file.

The Jenkins agent must reach the Kubernetes API server and must have `kubectl`
with built-in kustomize support installed. The deploy stage runs
`kubectl version --client`, `kubectl get --raw /readyz`, a check of the
`jenkins-deployer` ServiceAccount, and `kubectl auth can-i` checks for every
resource it applies before touching the cluster, so an unreachable API, bad
kubeconfig, missing CRD (CloudNativePG/KEDA), or missing permission fails
immediately with a useful error. No kubeconfig, token or API credential is
stored in Git or printed by the pipeline.

## Run the deployment

Enable the `DEPLOY_TO_K8S` build parameter. The test and build stages still run
first, then:

1. **Migrate database** (`RUN_MIGRATIONS=true`): `scripts/migrate-and-seed.sh`
   creates a short-lived pod from the API image, runs
   `alembic upgrade head` and deletes the pod. It runs before the rollout so
   new code never starts against the old schema.
2. **Deploy** (`scripts/deploy-jenkins.sh`):
   loads `KUBECONFIG` from the `jenkins-kubeconfig` credential, resolves the
   image tag (`IMAGE_TAG`, or the pushed build tag, or `84457a9`), verifies the
   API, the `jenkins-deployer` ServiceAccount and every required RBAC
   permission, renders the selected `K8S_OVERLAY` (default
   `overlays/jenkins-kind`), applies it, waits for the existing CloudNativePG
   cluster to be `Ready`, waits for the Redis/API/worker/sandbox-manager
   rollouts and prints deployments, Pods, PVCs and the exact image tags.
3. **Seed database** (`RUN_SEED=true`): `scripts/migrate-and-seed.sh` streams
   `problems/problems` into the tool pod and runs `python db/seed/seed.py`.
4. **Smoke test** (`SMOKE_TEST=true`): `scripts/smoke-test.sh` checks
   `/health/live`, `/health/ready`, `/api/v1/problems`, the worker Redis
   connection, and with `SMOKE_SUBMISSION=true` a full submission through
   API → Redis → worker → sandbox → PostgreSQL.
5. **On Deploy failure**, the stage-level `post { failure }` prints diagnostics,
   then `scripts/rollback-jenkins.sh` runs when `ROLLBACK_ON_FAILURE=true` and
   `scripts/deploy-jenkins.sh` had applied a manifest (the `.deploy-applied`
   marker). Set `ROLLBACK=true` to run only the rollback stage.

### Migrations and seed

`scripts/migrate-and-seed.sh` never exposes `DATABASE_URL` to Jenkins: the tool
pod reads it through `envFrom` `codeeval-secrets`. The same image that was
deployed is used for the migration. The problems directory comes from the
workspace checkout, not from the image.

```bash
export KUBECONFIG=./jenkins-kubeconfig
PROBLEMS_DIR=problems/problems MIGRATE=true SEED=true \
  IMAGE_TAG=84457a9 bash scripts/migrate-and-seed.sh
```

### Smoke test and rollback

```bash
export KUBECONFIG=./jenkins-kubeconfig
SMOKE_SUBMISSION=true bash scripts/smoke-test.sh
bash scripts/rollback-jenkins.sh
```

### Kind local builds (no registry push)

On `overlays/jenkins-kind` with `PUSH_IMAGES=false`, the pipeline imports the
images it just built into the kind node (`scripts/load-kind-images.sh`, which
runs `docker save | docker exec <node> ctr --namespace k8s.io images import -`)
before deploying. Set `IMAGE_TAG` to the tag built by the run (for example
`84457a9-j1`); `build-images.sh` honours it, the load stage imports that tag,
and `deploy-jenkins.sh` rewrites the pinned image tags to it. A non-empty
`IMAGE_TAG` is required here so the deployment spec changes and the new pods
use the freshly loaded image instead of a cached one.

Manual equivalent:

```bash
export KUBECONFIG=./jenkins-kubeconfig
export IMAGE_TAG=84457a9              # optional, defaults to the pinned tag
export OVERLAY=overlays/jenkins-kind  # use overlays/jenkins on a large cluster
bash scripts/deploy-jenkins.sh
```

To create the deployer identity on a new cluster:

```bash
kubectl apply -f ci/jenkins-rbac.yaml
```

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `cannot reach or authenticate to the Kubernetes API` | Jenkins cannot route to the API, or the token expired | Regenerate the kubeconfig with a reachable `SERVER`, rotate the credential |
| `ServiceAccount jenkins-deployer is missing` | RBAC manifest not applied | `kubectl apply -f ci/jenkins-rbac.yaml` |
| `required API is not installed` | CloudNativePG or KEDA CRDs absent | Install the operators before deploying |
| `missing permission` | Role out of date | Re-apply `ci/jenkins-rbac.yaml` |
| Rollout times out on `api` | Database/Redis not reachable or Secrets missing | Check `kubectl -n code-eval describe pod`, events, and `codeeval-secrets` |
| `api` pod `Pending` with `Insufficient cpu` | Production-sized overlay on a cluster that is too small | Deploy `K8S_OVERLAY=overlays/jenkins-kind`, or add node capacity |
| Rollout times out on `sandbox-manager` | No node labelled/tainted `code-eval.io/sandbox=true` | Label at least two sandbox nodes |
| Migration stage times out waiting for the tool pod | Image not reachable from the cluster, or `codeeval-secrets` missing | Check `kubectl -n code-eval describe pod codeeval-dbtool-*` and the image tag |
| Seed stage fails with `problems directory not found` | `code-evaluation-problems` was not checked out on the agent | Keep the `Checkout` stage enabled (it clones `problems`) |
| Smoke test fails on `/health/ready` | PostgreSQL or Redis unreachable | Check `codeeval-secrets`, the CNPG cluster and the Redis pod |
| Smoke test submission times out | No sandbox node, or the sandbox socket is unavailable | Check `sandbox-manager` logs and the dedicated sandbox nodes |
| `nothing was rolled back` | The deployment has only one revision | Nothing to undo; the previous image is already running |

## Required from the cluster administrator

- An existing `code-eval` namespace, CloudNativePG operator and `codeeval-db`
  cluster with its secrets, KEDA, HAProxy, frontend and monitoring stack.
- A default StorageClass for the Redis PVC.
- Existing application Secrets described in `docs/kubernetes.md`. They are not
  created or read by Jenkins.
- Public GHCR packages `code-eval-api`, `code-eval-worker` and
  `code-eval-sandbox-manager` at the deployed tag (`84457a9` by default, or the
  pushed build tag).
- The `jenkins-deployer` ServiceAccount, Role and RoleBinding from
  `ci/jenkins-rbac.yaml`.
- Network access from the Jenkins agent to the Kubernetes API server.
- `kubectl` with kustomize support on the Jenkins agent.
- The `jenkins-kubeconfig` Secret file credential in Jenkins, rotated according
  to the token lifetime.
- A CNI that enforces NetworkPolicy. The overlay applies a namespace-wide
  default-deny ingress policy, so the `allow-*` rules in
  `k8s/networkpolicies.yaml` must be applied together with the workloads; they
  permit the Redis, CloudNativePG, HAProxy and monitoring flows the platform
  depends on.
