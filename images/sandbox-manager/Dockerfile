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

# The Docker socket is granted at runtime, and only to this image.
USER 65534:65534
EXPOSE 8000

CMD ["uvicorn", "sandbox_manager.main:app", "--host", "0.0.0.0", "--port", "8000"]
