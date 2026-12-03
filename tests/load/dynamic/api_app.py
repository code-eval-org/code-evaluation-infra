import os
import re
import threading
import time

import redis
from fastapi.responses import Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from services.api.app.dependencies import configure_submission_store
from services.api.app.main import app
from dynamic.store import PostgresStore
from shared.celery import celery_app

BACKEND_ID = os.getenv("BACKEND_ID", os.uname().nodename)
QUEUE = os.getenv("CELERY_QUEUE", "evaluation")
CELERY_PING_CACHE_SECONDS = float(os.getenv("CELERY_PING_CACHE_SECONDS", "10"))

store = PostgresStore()
configure_submission_store(app, store)
redis_client = redis.Redis.from_url(
    os.getenv("REDIS_URL", "redis://redis:6379/0")
)
celery_ping_cache = {"at": 0.0, "value": 0}
celery_ping_lock = threading.Lock()


@app.on_event("shutdown")
def close_store() -> None:
    store.close()
    redis_client.close()


def _celery_workers_up() -> int:
    now = time.monotonic()
    if now - celery_ping_cache["at"] < CELERY_PING_CACHE_SECONDS:
        return celery_ping_cache["value"]
    if not celery_ping_lock.acquire(blocking=False):
        return celery_ping_cache["value"]
    try:
        try:
            replies = celery_app.control.inspect(timeout=0.5).ping() or {}
            workers_up = 1 if replies else 0
        except Exception:
            workers_up = 0
        celery_ping_cache["at"] = time.monotonic()
        celery_ping_cache["value"] = workers_up
        return workers_up
    finally:
        celery_ping_lock.release()

HTTP_REQUESTS = Counter(
    "codeeval_http_requests_total",
    "HTTP requests handled by the API",
    ["method", "path", "status"],
)
HTTP_DURATION = Histogram(
    "codeeval_http_request_duration_seconds",
    "HTTP request duration in seconds",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)

UUID_RE = re.compile(
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
    re.IGNORECASE,
)


def _normalize(path: str) -> str:
    return UUID_RE.sub("{id}", path)


@app.middleware("http")
async def observe(request, call_next):
    path = _normalize(request.url.path)
    started = time.perf_counter()
    response = await call_next(request)
    elapsed = time.perf_counter() - started
    HTTP_REQUESTS.labels(request.method, path, str(response.status_code)).inc()
    HTTP_DURATION.labels(request.method, path).observe(elapsed)
    response.headers["X-Backend"] = BACKEND_ID
    response.headers["Access-Control-Expose-Headers"] = "X-Backend"
    return response


def _dynamic_metrics() -> str:
    lines = [
        "# HELP codeeval_submissions_total Submissions grouped by status.",
        "# TYPE codeeval_submissions_total gauge",
    ]
    try:
        with store.connection(timeout=1.0) as conn:
            conn.execute(
                "INSERT INTO codeeval_heartbeat (id, observed_at) VALUES (TRUE, now()) "
                "ON CONFLICT (id) DO UPDATE SET observed_at = EXCLUDED.observed_at"
            )
            rows = conn.execute(
                "SELECT status, count(*)::bigint AS total FROM submissions GROUP BY status"
            ).fetchall()
            for row in rows:
                lines.append(
                    f'codeeval_submissions_total{{status="{row["status"]}"}} {row["total"]}'
                )
            freshness = conn.execute(
                "SELECT EXTRACT(EPOCH FROM (now() - max(observed_at))) AS freshness "
                "FROM codeeval_heartbeat"
            ).fetchone()["freshness"]
        lines.append("# HELP codeeval_db_metrics_available DB-backed metrics available.")
        lines.append("# TYPE codeeval_db_metrics_available gauge")
        lines.append("codeeval_db_metrics_available 1")
        lines.append(
            "# HELP codeeval_db_freshness_seconds Seconds since last DB heartbeat."
        )
        lines.append("# TYPE codeeval_db_freshness_seconds gauge")
        lines.append(f"codeeval_db_freshness_seconds {float(freshness or 0):.3f}")
    except Exception:
        lines.append("# HELP codeeval_db_metrics_available DB-backed metrics available.")
        lines.append("# TYPE codeeval_db_metrics_available gauge")
        lines.append("codeeval_db_metrics_available 0")

    try:
        depth = redis_client.llen(QUEUE)
        lines.append("# HELP celery_queue_length Current Celery queue depth.")
        lines.append("# TYPE celery_queue_length gauge")
        lines.append(f'celery_queue_length{{queue="{QUEUE}"}} {depth}')
    except redis.RedisError:
        pass

    workers_up = _celery_workers_up()
    lines.append("# HELP celery_worker_up At least one worker replies to Celery ping.")
    lines.append("# TYPE celery_worker_up gauge")
    lines.append(f"celery_worker_up {workers_up}")

    return "\n".join(lines) + "\n"


@app.get("/metrics", include_in_schema=False)
def metrics() -> Response:
    body = generate_latest().decode("utf-8") + _dynamic_metrics()
    return Response(content=body, media_type=CONTENT_TYPE_LATEST)
