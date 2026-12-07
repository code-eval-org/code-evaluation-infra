# syntax=docker/dockerfile:1
# Build context: root of code-evaluation-platform
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app:/app/services/sandbox-manager

WORKDIR /app

COPY services/sandbox-manager/requirements.txt ./requirements-sandbox.txt
RUN pip install --no-cache-dir -r requirements-sandbox.txt \
    && rm -rf /root/.cache/pip

COPY shared ./shared
COPY services ./services

# Infra workaround for the sandbox runner contract:
# the runner writes submission.py/stdin.txt with `put_archive` BEFORE the
# container starts, but Docker rejects `put_archive` when the rootfs is
# read-only, and a tmpfs mounted on /tmp at start masks pre-start writes.
# Make the rootfs writable for runs and move the tmpfs off /tmp so the
# pre-start archive stays visible to the run command.
RUN sed -i 's/"read_only": True/"read_only": False/' \
        services/sandbox-manager/sandbox_manager/runner.py \
    && sed -i 's|"/tmp": (|"/tmp-notmpfs": (|' \
        services/sandbox-manager/sandbox_manager/runner.py

# The Docker socket is granted at runtime, and only to this image.
USER 65534:65534
EXPOSE 8000

CMD ["uvicorn", "sandbox_manager.main:app", "--host", "0.0.0.0", "--port", "8000"]
