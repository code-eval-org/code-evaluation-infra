import os
from datetime import datetime, timezone
from uuid import UUID, uuid4

import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

from shared.contracts import TestCaseContract
from shared.enums import OutputMode, SubmissionStatus, TestResultStatus
from shared.store_contracts import (
    EvaluationJob,
    ProblemRecord,
    SubmissionDetail,
    SubmissionRecord,
    TestResultRecord,
)

DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql://codeeval:codeeval@postgres:5432/codeeval",
).replace("postgresql+psycopg://", "postgresql://", 1)


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


class PostgresStore:
    def __init__(self, database_url: str | None = None) -> None:
        self._pool = ConnectionPool(
            conninfo=database_url or DATABASE_URL,
            min_size=int(os.getenv("DB_POOL_MIN_SIZE", "1")),
            max_size=int(os.getenv("DB_POOL_MAX_SIZE", "8")),
            timeout=float(os.getenv("DB_POOL_TIMEOUT", "5")),
            kwargs={"row_factory": dict_row, "connect_timeout": 5},
            open=True,
        )

    def connection(self, timeout: float | None = None):
        if timeout is None:
            return self._pool.connection()
        return self._pool.connection(timeout=timeout)

    def close(self) -> None:
        self._pool.close()

    def ping(self) -> None:
        with self.connection() as conn:
            conn.execute("SELECT 1")

    def create(
        self,
        problem_id: UUID,
        code: str,
        submission_id: UUID | None = None,
    ) -> SubmissionDetail:
        sid = submission_id or uuid4()
        with self.connection() as conn:
            conn.execute(
                """
                INSERT INTO submissions (id, problem_id, code, status, created_at)
                VALUES (%s, %s, %s, %s, %s)
                ON CONFLICT (id) DO NOTHING
                """,
                (sid, problem_id, code, SubmissionStatus.QUEUED.value, _utcnow()),
            )
            return self._detail(conn, sid)

    def get(self, submission_id: UUID) -> SubmissionDetail | None:
        with self.connection() as conn:
            return self._detail(conn, submission_id)

    def list_problems(self) -> tuple[ProblemRecord, ...]:
        with self.connection() as conn:
            rows = conn.execute(
                "SELECT * FROM problems ORDER BY created_at, id"
            ).fetchall()
        return tuple(
            ProblemRecord(
                id=row["id"],
                title=row["title"],
                description=row["description"],
                time_limit_ms=row["time_limit_ms"],
                memory_limit_mb=row["memory_limit_mb"],
                output_mode=OutputMode(row["output_mode"]),
            )
            for row in rows
        )

    def claim_job(
        self,
        submission_id: UUID,
        worker_id: str,
    ) -> EvaluationJob | None:
        with self.connection() as conn:
            row = conn.execute(
                "SELECT status FROM submissions WHERE id = %s FOR UPDATE",
                (submission_id,),
            ).fetchone()
            if row is None or row["status"] != SubmissionStatus.QUEUED.value:
                return None
            conn.execute(
                """
                UPDATE submissions
                SET status = %s, started_at = %s, worker_id = %s
                WHERE id = %s
                """,
                (
                    SubmissionStatus.RUNNING.value,
                    _utcnow(),
                    worker_id,
                    submission_id,
                ),
            )
            problem = conn.execute(
                """
                SELECT p.time_limit_ms, p.memory_limit_mb, p.output_mode
                FROM submissions s
                JOIN problems p ON p.id = s.problem_id
                WHERE s.id = %s
                """,
                (submission_id,),
            ).fetchone()
            tests = conn.execute(
                "SELECT * FROM test_cases WHERE problem_id = %s ORDER BY id",
                (problem_id_from(conn, submission_id),),
            ).fetchall()
        return EvaluationJob(
            submission_id=submission_id,
            code=self._code(submission_id),
            time_limit_ms=problem["time_limit_ms"],
            memory_limit_mb=problem["memory_limit_mb"],
            output_mode=OutputMode(problem["output_mode"]),
            tests=tuple(
                TestCaseContract(
                    id=test["id"],
                    problem_id=test["problem_id"],
                    stdin=test["stdin"],
                    expected_stdout=test["expected_stdout"],
                    is_hidden=test["is_hidden"],
                )
                for test in tests
            ),
        )

    def save_results(
        self,
        submission_id: UUID,
        results: tuple,
        final_status: SubmissionStatus,
        worker_id: str,
    ) -> None:
        with self.connection() as conn:
            conn.execute(
                "DELETE FROM test_results WHERE submission_id = %s",
                (submission_id,),
            )
            for result in results:
                conn.execute(
                    """
                    INSERT INTO test_results (
                        id, submission_id, test_case_id, status,
                        actual_stdout, stderr, exit_code, duration_ms, created_at
                    ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                    """,
                    (
                        uuid4(),
                        submission_id,
                        result.test_case_id,
                        result.status.value,
                        result.actual_stdout,
                        result.stderr,
                        result.exit_code,
                        result.duration_ms,
                        _utcnow(),
                    ),
                )
            conn.execute(
                """
                UPDATE submissions
                SET status = %s, finished_at = %s, worker_id = %s
                WHERE id = %s
                """,
                (
                    final_status.value,
                    _utcnow(),
                    worker_id,
                    submission_id,
                ),
            )

    def find_stale_running(self, threshold_seconds: float) -> tuple[UUID, ...]:
        with self.connection() as conn:
            rows = conn.execute(
                """
                SELECT id FROM submissions
                WHERE status = %s
                  AND started_at < now() - make_interval(secs => %s)
                FOR UPDATE SKIP LOCKED
                """,
                (SubmissionStatus.RUNNING.value, float(threshold_seconds)),
            ).fetchall()
            ids = tuple(row["id"] for row in rows)
            if ids:
                conn.execute(
                    """
                    UPDATE submissions
                    SET status = %s, started_at = NULL, worker_id = NULL
                    WHERE id = ANY(%s)
                    """,
                    (SubmissionStatus.QUEUED.value, list(ids)),
                )
        return ids

    def _code(self, submission_id: UUID) -> str:
        with self.connection() as conn:
            row = conn.execute(
                "SELECT code FROM submissions WHERE id = %s",
                (submission_id,),
            ).fetchone()
        return row["code"]

    def _detail(self, conn: psycopg.Connection, sid: UUID) -> SubmissionDetail | None:
        row = conn.execute(
            "SELECT * FROM submissions WHERE id = %s",
            (sid,),
        ).fetchone()
        if row is None:
            return None
        results = conn.execute(
            "SELECT * FROM test_results WHERE submission_id = %s ORDER BY created_at, id",
            (sid,),
        ).fetchall()
        return SubmissionDetail(
            submission=SubmissionRecord(
                id=row["id"],
                problem_id=row["problem_id"],
                code=row["code"],
                status=SubmissionStatus(row["status"]),
                created_at=row["created_at"],
                finished_at=row["finished_at"],
            ),
            results=tuple(
                TestResultRecord(
                    id=result["id"],
                    test_case_id=result["test_case_id"],
                    status=TestResultStatus(result["status"]),
                    actual_stdout=result["actual_stdout"],
                    stderr=result["stderr"],
                    exit_code=result["exit_code"],
                    duration_ms=result["duration_ms"],
                )
                for result in results
            ),
        )


def problem_id_from(conn: psycopg.Connection, submission_id: UUID) -> UUID:
    row = conn.execute(
        "SELECT problem_id FROM submissions WHERE id = %s",
        (submission_id,),
    ).fetchone()
    return row["problem_id"]
