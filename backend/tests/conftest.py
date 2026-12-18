import os
import sys

import psycopg2
import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import app as exam_app  # noqa: E402

DATABASE_URL = os.environ.get("DATABASE_URL", "")


@pytest.fixture
def client():
    return exam_app.app.test_client()


@pytest.fixture
def db(monkeypatch):
    """A clean database for each test (tables dropped and re-created)."""
    if not DATABASE_URL:
        pytest.skip("set DATABASE_URL to a throwaway PostgreSQL database to run this test")
    conn = psycopg2.connect(DATABASE_URL)
    conn.autocommit = True
    with conn.cursor() as cur:
        cur.execute("DROP TABLE IF EXISTS answers, attempts, questions, exams CASCADE")
    conn.close()
    monkeypatch.setattr(exam_app, "DATABASE_URL", DATABASE_URL)
    monkeypatch.setattr(exam_app, "_schema_ready", False)
    monkeypatch.setattr(exam_app, "_question_cache", {})
    monkeypatch.setattr(exam_app, "cache", None)
    return DATABASE_URL


def answers_in_db(attempt_id):
    conn = psycopg2.connect(DATABASE_URL)
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT question_id, option FROM answers WHERE attempt_id = %s", (attempt_id,))
            return dict(cur.fetchall())
    finally:
        conn.close()
