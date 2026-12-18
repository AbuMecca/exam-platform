"""Smoke and flow tests for the exam API. CI runs these before every deploy."""

import fakeredis
import redis

import app as exam_app
from conftest import answers_in_db


def first_exam(client):
    exams = client.get("/api/exams").get_json()
    exam = client.get(f"/api/exams/{exams[0]['id']}").get_json()
    return exam


def correct_answers():
    """The right option for each MATH-2026 question, from the seed data."""
    return [correct for _, _, correct in exam_app.SEED_EXAMS[0][3]]


# ------------------------------------------------------------------- smoke --

def test_health_needs_no_database(client, monkeypatch):
    monkeypatch.setattr(exam_app, "DATABASE_URL", "")
    response = client.get("/api/health")
    assert response.status_code == 200
    assert response.get_json() == {"status": "ok"}
    assert response.headers["X-Served-By"]


def test_ready_reports_database(client, db):
    response = client.get("/api/ready")
    assert response.status_code == 200
    assert response.get_json()["database"] == "ok"


def test_database_down_returns_503(client, monkeypatch):
    monkeypatch.setattr(exam_app, "DATABASE_URL", "postgresql://nobody:x@127.0.0.1:1/none")
    monkeypatch.setattr(exam_app, "_schema_ready", False)
    assert client.get("/api/ready").status_code == 503


def test_exam_never_sends_correct_answers(client, db):
    exam = first_exam(client)
    assert len(exam["questions"]) == 5
    assert all("correct_option" not in q for q in exam["questions"])


# -------------------------------------------------------------- exam flow --

def test_full_exam_flow_without_cache(client, db):
    exam = first_exam(client)
    started = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0001"})
    assert started.status_code == 201
    attempt_id = started.get_json()["attempt_id"]

    q = [question["id"] for question in exam["questions"]]
    right = correct_answers()
    saved = client.put(f"/api/attempts/{attempt_id}/answers", json={"answers": {str(q[0]): right[0], str(q[1]): right[1]}})
    assert saved.status_code == 200
    assert saved.get_json()["store"] == "database"
    assert answers_in_db(attempt_id) == {q[0]: right[0], q[1]: right[1]}

    # Final submit adds one right and one wrong answer: score 3 of 5.
    final = {str(q[2]): right[2], str(q[3]): (right[3] + 1) % 4}
    result = client.post(f"/api/attempts/{attempt_id}/submit", json={"answers": final})
    assert result.status_code == 200
    data = result.get_json()
    assert data["submitted"] is True
    assert data["score"] == 3
    assert data["total_questions"] == 5


def test_start_twice_resumes_the_same_attempt(client, db):
    exam = first_exam(client)
    first = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0002"}).get_json()
    q = exam["questions"][0]["id"]
    client.put(f"/api/attempts/{first['attempt_id']}/answers", json={"answers": {str(q): 2}})

    again = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0002"})
    assert again.status_code == 200
    data = again.get_json()
    assert data["resumed"] is True
    assert data["attempt_id"] == first["attempt_id"]
    assert data["answers"] == {str(q): 2}


def test_submit_is_idempotent_and_locks_answers(client, db):
    exam = first_exam(client)
    attempt_id = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0003"}).get_json()["attempt_id"]
    q = exam["questions"][0]["id"]
    one = client.post(f"/api/attempts/{attempt_id}/submit", json={"answers": {str(q): correct_answers()[0]}}).get_json()
    two = client.post(f"/api/attempts/{attempt_id}/submit", json={"answers": {}}).get_json()
    assert one["score"] == two["score"] == 1
    assert one["submitted_at"] == two["submitted_at"]
    late = client.put(f"/api/attempts/{attempt_id}/answers", json={"answers": {str(q): 0}})
    assert late.status_code == 409


def test_bad_input_is_rejected(client, db):
    exams = client.get("/api/exams").get_json()
    math, physics = exams[0]["id"], exams[1]["id"]
    assert client.post(f"/api/exams/{math}/start", json={"student_id": "x"}).status_code == 400
    assert client.post("/api/exams/999/start", json={"student_id": "2026-0004"}).status_code == 404
    attempt_id = client.post(f"/api/exams/{math}/start", json={"student_id": "2026-0004"}).get_json()["attempt_id"]
    physics_q = client.get(f"/api/exams/{physics}").get_json()["questions"][0]["id"]
    math_q = client.get(f"/api/exams/{math}").get_json()["questions"][0]["id"]
    url = f"/api/attempts/{attempt_id}/answers"
    assert client.put(url, json={"answers": {str(physics_q): 0}}).status_code == 400  # other exam
    assert client.put(url, json={"answers": {str(math_q): 9}}).status_code == 400     # no such option
    assert client.put(url, json={"answers": {str(math_q): True}}).status_code == 400
    assert client.put(url, json={"answers": "nope"}).status_code == 400
    assert client.get("/api/attempts/999999").status_code == 404


# ------------------------------------------------------------------ cache --

def test_autosave_goes_to_cache_then_submit_persists(client, db, monkeypatch):
    fake = fakeredis.FakeRedis(decode_responses=True)
    monkeypatch.setattr(exam_app, "cache", fake)
    exam = first_exam(client)
    attempt_id = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0005"}).get_json()["attempt_id"]
    q = [question["id"] for question in exam["questions"]]
    right = correct_answers()

    saved = client.put(f"/api/attempts/{attempt_id}/answers", json={"answers": {str(q[0]): right[0]}})
    assert saved.get_json()["store"] == "cache"
    assert answers_in_db(attempt_id) == {}  # PostgreSQL untouched during the exam
    assert client.get(f"/api/attempts/{attempt_id}").get_json()["answers"] == {str(q[0]): right[0]}

    result = client.post(f"/api/attempts/{attempt_id}/submit", json={"answers": {str(q[1]): right[1]}}).get_json()
    assert result["score"] == 2
    assert answers_in_db(attempt_id) == {q[0]: right[0], q[1]: right[1]}
    assert fake.exists(exam_app.cache_key(attempt_id)) == 0


class BrokenRedis:
    def __getattr__(self, name):
        def fail(*args, **kwargs):
            raise redis.ConnectionError("cache node is down")
        return fail


def test_cache_down_falls_back_to_database(client, db, monkeypatch):
    monkeypatch.setattr(exam_app, "cache", BrokenRedis())
    exam = first_exam(client)
    attempt_id = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0006"}).get_json()["attempt_id"]
    q = exam["questions"][0]["id"]
    saved = client.put(f"/api/attempts/{attempt_id}/answers", json={"answers": {str(q): 1}})
    assert saved.status_code == 200
    assert saved.get_json()["store"] == "database"
    assert answers_in_db(attempt_id) == {q: 1}
    assert client.get("/api/ready").get_json()["cache"].startswith("unavailable")


def test_admin_stats(client, db):
    exam = first_exam(client)
    attempt_id = client.post(f"/api/exams/{exam['id']}/start", json={"student_id": "2026-0007"}).get_json()["attempt_id"]
    client.post(f"/api/attempts/{attempt_id}/submit", json={})
    stats = client.get("/api/admin/stats").get_json()
    assert stats[0] == {"exam": "MATH-2026", "started": 1, "submitted": 1, "average_score": 0.0}
