# syntax=docker/dockerfile:1
# Fixed,allowlisted image used for submitted Python code.
# Build from the root of code-evaluation-infra:
#   docker build -t code-eval-python:3.12-slim -f images/python-runner/Dockerfile .
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONHASHSEED=0

WORKDIR /tmp

# No application code, hidden tests, credentials, or network tools are baked in.
# The Sandbox Manager supplies /tmp/submission.py and /tmp/stdin.txt per run and
# overrides the command with an isolated shell redirect.
USER 65534:65534

CMD ["python", "--version"]
