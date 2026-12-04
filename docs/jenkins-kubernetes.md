# Jenkins to Kubernetes deployment

## Existing Jenkins pipeline

`ci/Jenkinsfile` is the pipeline maintained by Student 4. It already:

- checks out `code-evaluation-platform` into `platform`;
- runs backend, sandbox-manager, database and seed tests in Docker containers;
- builds `ghcr.io/code-eval-org/code-eval-api`, `code-eval-worker` and
  `code-eval-sandbox-manager` with the platform Git SHA;
- optionally pushes those images with `scripts/tag-and-push.sh` using the
  existing `ghcr-token` Jenkins credential.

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

The frontend is not built or pushed by this pipeline. It is pre-provisioned by
the cluster administrator and is not modified by the Jenkins deployment.

## Deployment overlay

`overlays/jenkins` applies the namespace-scoped platform workloads in
`code-eval` and pins the API, worker and sandbox-manager images to `84457a9`:

```bash
kubectl kustomize overlays/jenkins | grep 'image:'
```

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

The Role only allows the resources used by `overlays/jenkins`: ConfigMaps,
Services, ServiceAccounts, the Redis PVC, Deployments, HPAs, PDBs,
NetworkPolicies, CronJobs, KEDA ScaledObjects and read-only access to
CloudNativePG Clusters for the readiness wait. It also has read-only access to
Pods, Pod logs, Endpoints, Events and ReplicaSets for rollout and failure
diagnostics. It has no cluster-scoped permissions and no access to Secrets.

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
```

In Jenkins, create a **Secret file** credential with ID `jenkins-kubeconfig`
and upload the generated `jenkins-kubeconfig` file. Restrict access to that
credential to the pipeline. Delete the local generated file after uploading.

The token defaults to one hour. For a durable Jenkins installation, rotate the
file credential from a secured administrative job before expiry. If Jenkins
runs inside the cluster, prefer its Kubernetes plugin ServiceAccount token
instead of a long-lived kubeconfig file.

The Jenkins agent must reach the Kubernetes API server and must have `kubectl`
with built-in kustomize support installed. The deploy stage runs
`kubectl version` and `kubectl kustomize` first, so an unreachable API or a
missing client fails immediately with a useful error. No kubeconfig, token or
API credential is stored in Git or printed by the pipeline.

## Run the deployment

Enable the `DEPLOY_TO_K8S` build parameter. The existing stages still run first;
the new final stage:

1. loads `KUBECONFIG` from the `jenkins-kubeconfig` credential;
2. verifies the API, kustomize rendering and the `jenkins-deployer`
   ServiceAccount;
3. applies `overlays/jenkins`;
4. waits for the existing CloudNativePG cluster and the
   Redis/API/worker/sandbox-manager rollouts;
5. prints deployments, Pods and the exact image tags in use;
6. on failure, prints Pods, deployment descriptions and recent Events.

Manual equivalent:

```bash
export KUBECONFIG=./jenkins-kubeconfig
kubectl apply -f ci/jenkins-rbac.yaml
kubectl apply -k overlays/jenkins
kubectl -n code-eval wait --for=condition=Ready cluster.postgresql.cnpg.io/codeeval-db --timeout=600s
kubectl -n code-eval rollout status deployment/redis --timeout=180s
kubectl -n code-eval rollout status deployment/api --timeout=300s
kubectl -n code-eval rollout status deployment/worker --timeout=300s
kubectl -n code-eval rollout status deployment/sandbox-manager --timeout=300s
kubectl -n code-eval get deployment api worker sandbox-manager redis
kubectl -n code-eval get pods -o wide
```

## Required from the cluster administrator

- An existing `code-eval` namespace, CloudNativePG operator and `codeeval-db`
  cluster with its secrets, KEDA, HAProxy, frontend and monitoring stack.
- A default StorageClass for the Redis PVC.
- Existing application Secrets described in `docs/kubernetes.md`. They are not
  created or read by Jenkins.
- Public GHCR packages `code-eval-api`, `code-eval-worker` and
  `code-eval-sandbox-manager` at tag `84457a9`.
- The `jenkins-deployer` ServiceAccount, Role and RoleBinding from
  `ci/jenkins-rbac.yaml`.
- Network access from the Jenkins agent to the Kubernetes API server.
- `kubectl` with kustomize support on the Jenkins agent.
- The `jenkins-kubeconfig` Secret file credential in Jenkins, rotated according
  to the token lifetime.
