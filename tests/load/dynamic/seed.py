import os
import subprocess
import sys
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

import psycopg

DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql://codeeval:codeeval@postgres:5432/codeeval",
).replace("postgresql+psycopg://", "postgresql://", 1)

REFERENCE_DOUBLE = "n = int(input())\nprint(n * 2)\n"
REFERENCE_SUM = "a, b = map(int, input().split())\nprint(a + b)\n"


def _reference_output(code: str, stdin: str) -> str:
    completed = subprocess.run(
        [sys.executable, "-I", "-c", code],
        input=stdin,
        text=True,
        capture_output=True,
        timeout=2,
        check=True,
    )
    return completed.stdout.strip()


def _seed_case(conn, problem_id, index, stdin, code) -> None:
    case_id = uuid5(NAMESPACE_URL, f"codeeval://problem/{problem_id}/case/{index}")
    conn.execute(
        """
        INSERT INTO test_cases (id, problem_id, stdin, expected_stdout, is_hidden, created_at)
        VALUES (%s, %s, %s, %s, %s, %s)
        ON CONFLICT (id) DO NOTHING
        """,
        (
            case_id,
            problem_id,
            stdin,
            _reference_output(code, stdin),
            index % 2 == 1,
            datetime.now(timezone.utc),
        ),
    )


def main() -> None:
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS problems (
                id UUID PRIMARY KEY,
                title VARCHAR(200) NOT NULL,
                description TEXT NOT NULL,
                time_limit_ms INTEGER NOT NULL,
                memory_limit_mb INTEGER NOT NULL,
                output_mode VARCHAR(16) NOT NULL,
                created_at TIMESTAMPTZ NOT NULL
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS test_cases (
                id UUID PRIMARY KEY,
                problem_id UUID NOT NULL REFERENCES problems(id) ON DELETE CASCADE,
                stdin TEXT NOT NULL,
                expected_stdout TEXT NOT NULL,
                is_hidden BOOLEAN NOT NULL DEFAULT TRUE,
                created_at TIMESTAMPTZ NOT NULL
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS submissions (
                id UUID PRIMARY KEY,
                problem_id UUID NOT NULL REFERENCES problems(id) ON DELETE RESTRICT,
                code TEXT NOT NULL,
                status VARCHAR(32) NOT NULL,
                created_at TIMESTAMPTZ NOT NULL,
                started_at TIMESTAMPTZ,
                finished_at TIMESTAMPTZ,
                worker_id VARCHAR(128)
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS test_results (
                id UUID PRIMARY KEY,
                submission_id UUID NOT NULL REFERENCES submissions(id) ON DELETE CASCADE,
                test_case_id UUID REFERENCES test_cases(id) ON DELETE RESTRICT,
                status VARCHAR(32) NOT NULL,
                actual_stdout TEXT NOT NULL DEFAULT '',
                stderr TEXT NOT NULL DEFAULT '',
                exit_code INTEGER,
                duration_ms INTEGER NOT NULL DEFAULT 0,
                created_at TIMESTAMPTZ NOT NULL,
                CONSTRAINT uq_test_result_submission_case UNIQUE (submission_id, test_case_id)
            )
            """
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS ix_test_case_problem_id ON test_cases (problem_id)"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS ix_submission_status ON submissions (status)"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS ix_submission_created_at ON submissions (created_at)"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS ix_test_result_submission_id ON test_results (submission_id)"
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS codeeval_heartbeat (
                id BOOLEAN PRIMARY KEY DEFAULT TRUE,
                observed_at TIMESTAMPTZ NOT NULL
            )
            """
        )

        stamp = datetime.now(timezone.utc)
        conn.execute(
            "INSERT INTO codeeval_heartbeat (id, observed_at) VALUES (TRUE, %s) "
            "ON CONFLICT (id) DO UPDATE SET observed_at = EXCLUDED.observed_at",
            (stamp,),
        )

        seed = int(stamp.timestamp())
        problems = (
            (
                "double-it",
                "Double It",
                "Read one integer and print twice its value.",
                REFERENCE_DOUBLE,
                lambda r: str(r.randint(1, 10000)),
            ),
            (
                "sum-pair",
                "Sum Pair",
                "Read two integers and print their sum.",
                REFERENCE_SUM,
                lambda r: f"{r.randint(1, 5000)} {r.randint(1, 5000)}",
            ),
        )
        for name, title, description, code, generator in problems:
            import random

            random_source = random.Random(f"{seed}:{name}")
            problem_id = uuid5(NAMESPACE_URL, f"codeeval://problem/{name}")
            conn.execute(
                """
                INSERT INTO problems (
                    id, title, description, time_limit_ms, memory_limit_mb,
                    output_mode, created_at
                ) VALUES (%s, %s, %s, %s, %s, %s, %s)
                ON CONFLICT (id) DO NOTHING
                """,
                (problem_id, title, description, 5000, 256, "normalized", stamp),
            )
            for index in range(5):
                _seed_case(conn, problem_id, index, generator(random_source), code)
    print("dynamic seed ready")


if __name__ == "__main__":
    main()
