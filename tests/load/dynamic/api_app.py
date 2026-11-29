import os
import re
import time

import psycopg
import redis
from psycopg.rows import dict_row
from fastapi.responses import Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from dynamic.store import DATABASE_URL
from services.api.app.dependencies import configure_submission_store
from services.api.app.main import app
from dynamic.store import PostgresStore
from shared.celery import celery_app

BACKEND_ID = os.getenv("BACKEND_ID", os.uname().nodename)
QUEUE = os.getenv("CELERY_QUEUE", "evaluation")

configure_submission_store(app, PostgresStore())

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
    with psycopg.connect(
        DATABASE_URL, row_factory=dict_row, connect_timeout=5
    ) as conn:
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
    lines.append("# HELP codeeval_db_freshness_seconds Seconds since last DB heartbeat.")
    lines.append("# TYPE codeeval_db_freshness_seconds gauge")
    lines.append(f"codeeval_db_freshness_seconds {float(freshness or 0):.3f}")

    client = redis.Redis.from_url(os.getenv("REDIS_URL", "redis://redis:6379/0"))
    try:
        depth = client.llen(QUEUE)
        lines.append("# HELP celery_queue_length Current Celery queue depth.")
        lines.append("# TYPE celery_queue_length gauge")
        lines.append(f'celery_queue_length{{queue="{QUEUE}"}} {depth}')
    except redis.RedisError:
        pass
    finally:
        client.close()

    try:
        replies = celery_app.control.inspect(timeout=0.5).ping() or {}
        workers_up = 1 if replies else 0
    except Exception:
        workers_up = 0
    lines.append("# HELP celery_worker_up At least one worker replies to Celery ping.")
    lines.append("# TYPE celery_worker_up gauge")
    lines.append(f"celery_worker_up {workers_up}")

    return "\n".join(lines) + "\n"


@app.get("/metrics", include_in_schema=False)
def metrics() -> Response:
    body = generate_latest().decode("utf-8") + _dynamic_metrics()
    return Response(content=body, media_type=CONTENT_TYPE_LATEST)
