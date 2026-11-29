FROM python:3.12-slim

WORKDIR /app

COPY index.html /app/index.html

RUN useradd -u 10001 -m app && chown -R app:app /app

USER 10001

EXPOSE 3000

CMD ["python", "-m", "http.server", "3000", "--bind", "0.0.0.0", "--directory", "/app"]
