# Docker Compose (Student 3)

Full local stack: PostgreSQL, Redis, API, worker, frontend, and Sandbox Manager.

## Prerequisites

Clone the three repositories as siblings:

```text
parent/
  code-evaluation-platform/
  code-evaluation-infra/
  code-evaluation-frontend/
```

Build the fixed runner image first (see `../images/README.md`), then:

```bash
cd code-evaluation-infra/compose
cp .env.example .env        # replace the placeholder password and token
docker compose config       # validate interpolation
docker compose up -d --build
```

The frontend reads `API_BASE_URL` at runtime. Compose defaults it to
`http://localhost:8000`; Kubernetes leaves it empty so browser requests use the
same-origin `/api/v1` route through HAProxy.

Useful commands:

```bash
docker compose logs -f sandbox-manager
docker compose ps
docker compose down -v      # also removes the PostgreSQL volume
```

## Trust boundary

- `/var/run/docker.sock` is mounted **only** into `sandbox-manager`.
- API, worker, postgres, redis, and frontend containers have no socket mount.
- `sandbox-manager` uses a non-root user plus the host `docker` GID (`DOCKER_GID`, usually `999`). Check with `stat -c '%g' /var/run/docker.sock` on Linux.
- Submitted code runs in short-lived containers created by the Sandbox Manager with `network_mode=none`, dropped capabilities, no-new-privileges, a read-only root filesystem with `tmpfs=/tmp`, and CPU/memory/PID/file-size/wall-clock limits. Each container is removed after the run.
- Secrets live in `compose/.env`, which is gitignored. Never commit real values.

## Handoff

Student 4 consumes these images and the `.env.example` secret names for CI. Student 5 translates the Compose security settings into Kubernetes pod security contexts and probes.
