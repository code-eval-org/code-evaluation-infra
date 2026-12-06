# Failure recovery runbook

## Worker recovery demo

1. Start a submission and note its `submission_id`:

```bash
curl -s -X POST http://haproxy/api/v1/submissions \
  -H 'Content-Type: application/json' \
  -d '{"problem_id":"00000000-0000-0000-0000-000000000001","code":"print(2*2)"}'
```

2. Kill the worker holding the job while it is `running`:

```bash
kubectl -n code-eval get pods -l app=worker
kubectl -n code-eval delete pod <worker-pod> --grace-period=0 --force
```

3. Confirm redelivery (`task_acks_late`, `task_reject_on_worker_lost`, prefetch 1) or the stale-job sweeper requeue. The sweeper runs as a CronJob every minute; trigger it manually with:

```bash
kubectl -n code-eval create job --from=cronjob/stale-job-sweeper sweeper-manual
kubectl -n code-eval logs job/sweeper-manual
```

Check the queue depth while the job is pending:

```bash
kubectl -n code-eval logs -l app=worker -f
kubectl -n code-eval exec deploy/api -- python -c \
  "import os,psycopg2; c=psycopg2.connect(os.environ['DATABASE_URL']); \
   cur=c.cursor(); cur.execute('select status from submissions where id=%s', ('<submission_id>',)); print(cur.fetchone())"
curl -s http://haproxy/api/v1/submissions/<submission_id>
```

4. Verify the terminal status and `test_results` rows in PostgreSQL, and check the API response matches. A stuck `running` submission older than `time_limit_ms` plus the grace period is reset to `queued` with cleared claim metadata by the sweeper.

## Sandbox orphan cleanup

On each sandbox-manager start the service must remove containers whose label `submission_id` belongs to a terminal job. Manual check on a sandbox node:

```bash
docker ps -a --filter label=code-eval.managed=true
docker ps -aq --filter label=code-eval.managed=true | xargs -r docker rm -f
```

The wall-clock timeout must kill and remove the container; `SandboxContainersLeak` alerts after more than 20 live containers for 10 minutes.

## Database failover

CloudNativePG handles primary failure automatically with `primaryUpdateStrategy: unsupervised` and three instances (two in staging). The API/worker always write through `codeeval-db-rw`; HAProxy frontend `pg_write` points at that service, so no application change is needed. Read traffic may use `codeeval-db-ro`.

```bash
kubectl -n code-eval get cluster codeeval-db
kubectl -n code-eval describe cluster codeeval-db
kubectl -n code-eval get pods -l cnpg.io/cluster=codeeval-db
```

If the cluster reports `ContinuousArchiving`/`Failingover` for more than five minutes, escalate to the database owner; do not manually delete the primary pod.

## Rate limit verification

```bash
for i in $(seq 1 130); do
  curl -s -o /dev/null -w '%{http_code}\n' -H 'X-API-Key: demo-token' http://haproxy/api/v1/problems
done | sort | uniq -c
```

Expect `200` responses followed by `429`. Confirm the `RateLimitSpike` alert and the HAProxy dashboard panel.

## Rollback

Student 4's pipeline deploys `overlays/jenkins-kind` by default (one replica per
workload for a single-node cluster); use `overlays/jenkins` on a production-sized
cluster via the `K8S_OVERLAY` parameter. The overlay manages the API, worker and
sandbox-manager; the CNPG cluster, HAProxy and frontend are prepared by the
administrator. For a rollback, redeploy the previous immutable tag without
editing Git:

```bash
export KUBECONFIG=./jenkins-kubeconfig
IMAGE_TAG=<previous-sha> bash scripts/deploy-jenkins.sh
```

To change the persistent default, edit the overlay and reapply it:

```bash
cd overlays/jenkins
kustomize edit set image ghcr.io/code-eval-org/code-eval-api:<previous-sha>
kustomize edit set image ghcr.io/code-eval-org/code-eval-worker:<previous-sha>
kustomize edit set image ghcr.io/code-eval-org/code-eval-sandbox-manager:<previous-sha>
kubectl apply -k .
kubectl -n code-eval rollout status deploy/api
kubectl -n code-eval rollout status deploy/worker
kubectl -n code-eval rollout status deploy/sandbox-manager
```

Database schema rollbacks are owned by Student 2 (Alembic downgrade) and are never performed automatically.
