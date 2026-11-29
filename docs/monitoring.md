# Monitoring

## Endpoints

| Component | Address | Purpose |
| --- | --- | --- |
| Prometheus | `prometheus:9090` | `/graph`, `/-/ready`, `/-/healthy`, `/-/reload` |
| Alertmanager | `alertmanager:9093` | `#/alerts`, `/-/ready` |
| Grafana | `grafana:3000` (LoadBalancer) | Dashboards in folder `CodeEval` |
| API health | `api:8000/health/live`, `/health/ready` | Kubernetes probes and HAProxy `httpchk` |
| HAProxy stats | `haproxy-stats:8404/stats` | Backend health and 429 counters |
| Exporters | `node-exporter:9100`, `kube-state-metrics:8080`, `postgres-exporter:9187`, `redis-exporter:9121`, `haproxy-exporter:9101` | Infrastructure metrics |

Prometheus loads rules from ConfigMap `codeeval-alert-rules` mounted at `/etc/prometheus/rules`. The API and Sandbox Manager do not expose `/metrics` yet, so they are scraped through kube-state-metrics, HAProxy stats and the celery-exporter sidecar. Reload after editing a ConfigMap:

```bash
kubectl -n code-eval rollout restart deploy/prometheus
curl -X POST http://prometheus:9090/-/reload
```

## Dashboard

Three dashboards are provisioned read-only into the `CodeEval` folder:

- `codeeval-main` (`monitoring/grafana-dashboard.json`): application health and SLOs — API replicas, workers up, sandbox containers, queue depth, p95 duration, verdicts, timeouts, OOM kills, replication lag, rate-limit denials and traffic per API replica.
- `codeeval-k8s-traffic` (`monitoring/kubernetes-traffic.json`): Kubernetes traffic — ready replicas, available Endpoints, service request rates, request/denial rates, HPA desired/current replicas and per-deployment readiness.
- `codeeval-load-balancing` (`monitoring/load-balancing.json`): load balancing and autoscaling — servers UP, requests and active sessions per replica, traffic distribution %, backend health, queue depth vs worker replicas and API HPA bounds.

The last two dashboards use `kube-state-metrics`, so they are fully populated only in-cluster. In the local Docker harness the HAProxy panels (`haproxy_server_*`) and Celery queue panel still show data; `kube_*` panels are the expected Kubernetes-only contract.

## Metrics contract

Application teams must expose these names on `/metrics`; the exporter names are listed as fallbacks in the dashboard and alerts.

| Metric | Type | Producer |
| --- | --- | --- |
| `codeeval_submissions_total{status}` | counter | future API/worker instrumentation |
| `codeeval_task_duration_ms_bucket` | histogram | future worker instrumentation |
| `celery_queue_length{queue="evaluation"}` | gauge | celery-exporter (active) |
| `celery_worker_up` | gauge | celery-exporter (active) |
| `kube_deployment_status_replicas_available{deployment="api"}` | gauge | kube-state-metrics (active) |
| `codeeval_worker_heartbeat_timestamp` | gauge | future worker instrumentation |
| `codeeval_sandbox_timeouts_total` | counter | sandbox-manager |
| `codeeval_sandbox_oom_kills_total` | counter | sandbox-manager |
| `codeeval_sandbox_containers` | gauge | sandbox-manager |
| `haproxy_frontend_http_responses_total{code}` | counter | haproxy-exporter |

## Alerts

Defined in `alerts/codeeval-alerts.yaml`: `CeleryQueueBacklog`, `WorkerHeartbeatMissing`, `HighTimeoutRate`, `HighFailureRate`, `SandboxOOMKills`, `SandboxContainersLeak`, `APIHealthDown`, `RedisDown`, `PostgresDown`, `PostgresReplicationLag`, `PodCrashLooping`, `RateLimitSpike`.

Critical alerts repeat every hour; warnings every four hours. All alerts go to receiver `codeeval-webhook` at `http://alert-webhook.code-eval.svc.cluster.local:8080/notify`; point that service at the team's chat or pager in the deployment environment. No real webhook URL is stored in git.

## Rate limiting

HAProxy tracks two sliding windows in `k8s/haproxy.yaml`:

- `rate_ip`: client source IP, deny above 120 requests per 10 seconds.
- `rate_token`: value of `X-API-Key`, deny above 600 requests per 10 seconds.

Both return HTTP 429. The `RateLimitSpike` alert and the dashboard panel use `haproxy_frontend_requests_denied_total{frontend="http_in"}`. Adjust the thresholds in the ConfigMap and reload HAProxy with `kubectl -n code-eval rollout restart deploy/haproxy`.
