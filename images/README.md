# Images (Student 3)

Build contexts:

| Dockerfile | Context | Purpose |
| --- | --- | --- |
| `api/Dockerfile` | root of `code-evaluation-platform` | FastAPI submission API |
| `worker/Dockerfile` | root of `code-evaluation-platform` | Celery evaluation worker |
| `sandbox-manager/Dockerfile` | root of `code-evaluation-platform` | Only service with the Docker socket |
| `frontend/Dockerfile` | root of `code-evaluation-frontend` | Next.js dashboard |
| `python-runner/Dockerfile` | root of `code-evaluation-infra` | Fixed allowlisted runner image |

All service images run as UID/GID `65534` and never contain hidden tests or credentials.

## Build the fixed runner

```bash
cd code-evaluation-infra
docker build -t code-eval-python:3.12-slim -f images/python-runner/Dockerfile .
```

The tag must match `SANDBOX_IMAGE` and `SANDBOX_ALLOWED_IMAGES`. Do not use `latest` for deployments.

## Build the application images

Assuming sibling repositories:

```bash
cd ..
docker build -t code-evaluation-api:dev -f code-evaluation-infra/images/api/Dockerfile code-evaluation-platform
docker build -t code-evaluation-worker:dev -f code-evaluation-infra/images/worker/Dockerfile code-evaluation-platform
docker build -t code-evaluation-sandbox:dev -f code-evaluation-infra/images/sandbox-manager/Dockerfile code-evaluation-platform
docker build -t code-evaluation-frontend:dev -f code-evaluation-infra/images/frontend/Dockerfile code-evaluation-frontend
```

Student 4 owns SHA-tagged builds and registry pushes; these commands are for local development only.
