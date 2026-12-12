#!/usr/bin/env bash
# Post-deployment smoke test.
#
# Runs from the Jenkins agent using `kubectl exec`, so it exercises the real
# in-cluster pods and the same DATABASE_URL/Redis configuration they use:
#   - API liveness and readiness (readiness checks PostgreSQL + Celery Redis);
#   - the problems endpoint (proves the seed ran and the DB is readable);
#   - the worker broker connection;
#   - optionally an end-to-end submission (API -> Redis -> worker -> sandbox -> DB).
#
# Required environment:
#   KUBECONFIG             Path to the kubeconfig provided by Jenkins.
# Optional environment:
#   NAMESPACE              Target namespace (default: code-eval).
#   SMOKE_SUBMISSION       "true" to run an end-to-end submission (default: false).
#   SMOKE_REQUIRE_PROBLEMS "true" to fail when no problem is seeded (default: true).
#   SMOKE_PROBLEM_ID       Problem UUID to submit (default: first seeded problem).
#   SMOKE_CODE             Program to submit (default: a correct solution to Double It).
#   SMOKE_EXPECTED         Comma-separated terminal statuses to accept (default: passed).
#   SMOKE_TIMEOUT_S        Seconds to wait for the submission (default: 180).
set -euo pipefail

NAMESPACE="${NAMESPACE:-code-eval}"
SMOKE_SUBMISSION="${SMOKE_SUBMISSION:-false}"
SMOKE_REQUIRE_PROBLEMS="${SMOKE_REQUIRE_PROBLEMS:-true}"
SMOKE_PROBLEM_ID="${SMOKE_PROBLEM_ID:-}"
SMOKE_CODE="${SMOKE_CODE:-print(int(input()) * 2)}"
SMOKE_EXPECTED="${SMOKE_EXPECTED:-passed}"
SMOKE_TIMEOUT_S="${SMOKE_TIMEOUT_S:-180}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

: "${KUBECONFIG:?KUBECONFIG must point to the kubeconfig provided by Jenkins}"
command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed on the Jenkins agent"

for deployment in api worker sandbox-manager redis; do
  if kubectl -n "$NAMESPACE" get deployment "$deployment" >/dev/null 2>&1; then
    kubectl -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout=120s >/dev/null \
      || die "deployment/$deployment is not available"
  fi
done

api_pod="$(kubectl -n "$NAMESPACE" get pods -l app=api -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
[[ -n "$api_pod" ]] || die "no api pod found in namespace $NAMESPACE"

worker_pod="$(kubectl -n "$NAMESPACE" get pods -l app=worker -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
[[ -n "$worker_pod" ]] || die "no worker pod found in namespace $NAMESPACE"

log "Checking worker broker connection on $worker_pod"
kubectl -n "$NAMESPACE" exec "$worker_pod" -c worker -- python -c \
  'import os, redis; assert redis.from_url(os.environ["CELERY_BROKER_URL"]).ping(); print("redis: ok")' \
  || die "worker cannot reach the Celery broker"

log "Running API checks on $api_pod"
kubectl -n "$NAMESPACE" exec -i "$api_pod" -- python - \
  "$SMOKE_SUBMISSION" "$SMOKE_REQUIRE_PROBLEMS" "$SMOKE_PROBLEM_ID" \
  "$SMOKE_CODE" "$SMOKE_TIMEOUT_S" "$SMOKE_EXPECTED" <<'PY'
import json
import sys
import time
import urllib.error
import urllib.request

submission, require_problems, problem_id, code, timeout_s, expected = sys.argv[1:7]
do_submission = submission == "true"
require_problems = require_problems == "true"
timeout_s = int(timeout_s)
expected = {item.strip() for item in expected.split(",") if item.strip()}
terminal = {"passed", "failed", "error", "timed_out"}
base = "http://127.0.0.1:8000"


def request(method, path, payload=None):
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=15) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except Exception as exc:  # connection refused, timeout, DNS, ...
        return None, str(exc).encode("utf-8")


failures = []
problems = []

for path in ("/health/live", "/health/ready"):
    status, body = request("GET", path)
    print(f"{path}: {status if status is not None else 'unreachable'}")
    if status != 200:
        failures.append(f"{path} returned {status}: {body[:200]!r}")

status, body = request("GET", "/api/v1/problems")
if status == 200:
    try:
        problems = json.loads(body)
    except json.JSONDecodeError:
        problems = []
    print(f"/api/v1/problems: {status} ({len(problems)} problem(s))")
    if require_problems and not problems:
        failures.append("no problems are seeded (run the seed stage)")
else:
    print(f"/api/v1/problems: {status if status is not None else 'unreachable'}")
    failures.append(f"/api/v1/problems returned {status}: {body[:200]!r}")

if do_submission and not failures:
    pid = problem_id or (problems[0]["id"] if problems else None)
    if not pid:
        if require_problems:
            failures.append("cannot run the submission smoke test: no problem available")
        else:
            print("no problem available; skipping the submission smoke test")
    else:
        status, body = request("POST", "/api/v1/submissions",
                               {"problem_id": pid, "code": code})
        if status not in (200, 201, 202):
            failures.append(f"submission POST returned {status}: {body[:200]!r}")
        else:
            created = json.loads(body)
            submission_id = created["id"]
            print(f"submission {submission_id}: queued")
            last_status = None
            deadline = time.time() + timeout_s
            while time.time() < deadline:
                status, body = request("GET", f"/api/v1/submissions/{submission_id}")
                if status != 200:
                    failures.append(
                        f"submission GET returned {status}: {body[:200]!r}")
                    break
                last_status = json.loads(body)["status"]
                if last_status != created.get("status") and last_status != "queued":
                    print(f"submission {submission_id}: {last_status}")
                if last_status in terminal:
                    break
                time.sleep(3)
            else:
                failures.append(
                    f"submission {submission_id} did not finish within {timeout_s}s")
            if last_status in terminal and last_status not in expected:
                failures.append(
                    f"submission {submission_id} ended '{last_status}', "
                    f"expected one of {sorted(expected)}")
            elif last_status in expected:
                print(f"submission {submission_id}: {last_status} (expected)")

if failures:
    print("SMOKE FAILED:")
    for failure in failures:
        print(f"  - {failure}")
    sys.exit(1)

print("SMOKE OK")
PY

log "Smoke test passed"
