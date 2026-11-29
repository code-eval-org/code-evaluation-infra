import os

from dynamic.store import PostgresStore
from services.worker.worker import tasks
from services.worker.worker.store import configure_evaluation_store
from shared.celery import celery_app

configure_evaluation_store(PostgresStore())

if __name__ == "__main__":
    celery_app.worker_main(
        [
            "worker",
            "--loglevel=INFO",
            "--queues",
            os.getenv("CELERY_QUEUE", "evaluation"),
            "--concurrency",
            os.getenv("WORKER_CONCURRENCY", "1"),
            "--without-gossip",
            "--without-mingle",
        ]
    )
