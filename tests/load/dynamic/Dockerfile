FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONPATH=/app

WORKDIR /app

COPY code-evaluation-platform/requirements-dev.txt /app/requirements-dev.txt
COPY code-evaluation-platform/services /app/services
COPY code-evaluation-platform/shared /app/shared
COPY code-evaluation-platform/db /app/db

RUN pip install --no-cache-dir \
    -r /app/requirements-dev.txt \
    "psycopg[binary]>=3.2,<4" \
    "psycopg_pool>=3.2,<4" \
    "prometheus-client>=0.20,<1"

COPY code-evaluation-infra/tests/load/dynamic /app/dynamic

EXPOSE 8000
