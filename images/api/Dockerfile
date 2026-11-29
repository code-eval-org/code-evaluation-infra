# syntax=docker/dockerfile:1
# Build context: root of code-evaluation-platform
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app

WORKDIR /app

COPY services/api/requirements.txt ./requirements-api.txt
COPY db/requirements.txt ./requirements-db.txt
RUN pip install --no-cache-dir -r requirements-api.txt -r requirements-db.txt \
    && rm -rf /root/.cache/pip

COPY shared ./shared
COPY services ./services
COPY db ./db

USER 65534:65534
EXPOSE 8000

CMD ["uvicorn", "services.api.app.main:app", "--host", "0.0.0.0", "--port", "8000"]
