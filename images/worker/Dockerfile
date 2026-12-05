# syntax=docker/dockerfile:1
# Build context: root of code-evaluation-platform
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app

WORKDIR /app

COPY services/worker/requirements.txt ./requirements-worker.txt
COPY db/requirements.txt ./requirements-db.txt
RUN pip install --no-cache-dir -r requirements-worker.txt -r requirements-db.txt \
    && rm -rf /root/.cache/pip

COPY shared ./shared
COPY services ./services
COPY db ./db

USER 65534:65534

CMD ["celery", "-A", "db.worker_app:celery_app", "worker", \
     "--loglevel=INFO", "-Q", "evaluation", "--concurrency=1"]
