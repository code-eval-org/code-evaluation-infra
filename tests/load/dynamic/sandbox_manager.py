import math
import os
import resource
import signal
import subprocess
import sys
import time

from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import Response
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)

from shared.config import settings
from shared.contracts import SandboxRunRequest, SandboxRunResponse

app = FastAPI(title="Code Evaluation Local Sandbox Manager")

RUNS = Counter("codeeval_sandbox_runs_total", "Sandbox runs", ["status"])
DURATION = Histogram(
    "codeeval_task_duration_ms",
    "Sandbox run duration in milliseconds",
    buckets=(10, 50, 100, 250, 500, 1000, 5000, 15000),
)
ACTIVE = Gauge("codeeval_sandbox_containers", "Active sandbox executions")
TIMEOUTS = Counter("codeeval_sandbox_timeouts_total", "Sandbox timeouts")
OOM = Counter("codeeval_sandbox_oom_kills_total", "Sandbox memory kills")


def _apply_limits(memory_limit_mb: int, time_limit_ms: int):
    def apply() -> None:
        memory_bytes = memory_limit_mb * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (memory_bytes, memory_bytes))
        cpu_seconds = max(1, math.ceil(time_limit_ms / 1000))
        resource.setrlimit(resource.RLIMIT_CPU, (cpu_seconds, cpu_seconds + 1))

    return apply


@app.post("/runs", response_model=SandboxRunResponse)
def run(
    request: SandboxRunRequest,
    authorization: str | None = Header(default=None),
    x_caller_service: str | None = Header(default=None),
) -> SandboxRunResponse:
    if (
        authorization != f"Bearer {settings.sandbox_manager_token}"
        or x_caller_service != "worker"
    ):
        raise HTTPException(status_code=401, detail="unauthorized caller")

    ACTIVE.inc()
    started = time.perf_counter()
    status = "ok"
    timed_out = False
    oom_killed = False
    stdout = ""
    stderr = ""
    exit_code: int | None = None
    try:
        completed = subprocess.run(
            [sys.executable, "-I", "-c", request.code],
            input=request.stdin,
            text=True,
            capture_output=True,
            timeout=request.limits.wall_timeout_ms / 1000,
            preexec_fn=_apply_limits(
                request.limits.memory_limit_mb,
                request.limits.time_limit_ms,
            ),
        )
        stdout = completed.stdout
        stderr = completed.stderr
        exit_code = completed.returncode
        oom_killed = "MemoryError" in stderr
        timed_out = completed.returncode in (
            -signal.SIGKILL,
            -signal.SIGXCPU,
        )
        if oom_killed:
            status = "oom"
        elif timed_out:
            status = "timed_out"
        elif completed.returncode != 0:
            status = "nonzero"
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        status = "timed_out"
        stdout = exc.stdout or "" if isinstance(exc.stdout, str) else ""
        stderr = exc.stderr or "" if isinstance(exc.stderr, str) else "time limit exceeded"
        exit_code = None
    except Exception as exc:
        status = "error"
        stderr = str(exc)
        exit_code = None
    finally:
        elapsed_ms = int((time.perf_counter() - started) * 1000)
        ACTIVE.dec()
        DURATION.observe(elapsed_ms)
        RUNS.labels(status).inc()
        if timed_out:
            TIMEOUTS.inc()
        if oom_killed:
            OOM.inc()

    return SandboxRunResponse(
        stdout=stdout,
        stderr=stderr,
        exit_code=exit_code,
        duration_ms=elapsed_ms,
        timed_out=timed_out,
        oom_killed=oom_killed,
    )


@app.get("/health/live")
def live() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/health/ready")
def ready() -> dict[str, str]:
    return {"status": "ready"}


@app.get("/healthz")
def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/readyz")
def readyz() -> dict[str, str]:
    return {"status": "ready"}


@app.get("/metrics")
def metrics() -> Response:
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)
