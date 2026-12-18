"""Exam API for the National E-Learning & Online Examination Platform (case study #7).

A mock of the "Exam Session" tier: stateless, so any number of copies can run
behind the load balancer.

Settings (environment variables):
  DATABASE_URL  PostgreSQL connection string: the durable "exam vault".
                Required by everything except /api/health.
  REDIS_URL     Optional, e.g. redis://cache:6379/0. When set, the auto-saves
                students send every 10 seconds go to Redis, and PostgreSQL is
                only written on start and on final submit. If Redis stops
                answering, the API falls back to PostgreSQL (design for failure).
  APP_VERSION   Set at build time (the git commit), shown by /api/info so you
                can see a CI/CD deploy go live.
"""

import json
import logging
import os
import re
import socket
from contextlib import contextmanager

import psycopg2
import psycopg2.extras
import redis
from flask import Flask, jsonify, request

app = Flask(__name__)
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("exam-api")

DATABASE_URL = os.environ.get("DATABASE_URL", "")
REDIS_URL = os.environ.get("REDIS_URL", "")
APP_VERSION = os.environ.get("APP_VERSION", "dev")
HOSTNAME = socket.gethostname()  # the container or task ID: shows which copy answered

cache = (
    redis.Redis.from_url(REDIS_URL, socket_timeout=0.5, socket_connect_timeout=0.5, decode_responses=True)
    if REDIS_URL
    else None
)
CACHE_TTL_SECONDS = 6 * 3600  # an exam session never lasts longer than this

STUDENT_ID = re.compile(r"^[A-Za-z0-9-]{3,32}$")


# ---------------------------------------------------------------- database --

@contextmanager
def transaction():
    """One connection and one transaction: commits on success, rolls back on error."""
    if not DATABASE_URL:
        raise psycopg2.OperationalError("DATABASE_URL is not set")
    conn = psycopg2.connect(DATABASE_URL, connect_timeout=3)
    try:
        with conn, conn.cursor() as cur:
            yield cur
    finally:
        conn.close()


def query(sql, params=()):
    with transaction() as cur:
        cur.execute(sql, params)
        return cur.fetchall() if cur.description else None


SCHEMA = """
CREATE TABLE IF NOT EXISTS exams (
    id               SERIAL PRIMARY KEY,
    code             TEXT UNIQUE NOT NULL,
    title            TEXT NOT NULL,
    duration_minutes INT  NOT NULL
);
CREATE TABLE IF NOT EXISTS questions (
    id             SERIAL PRIMARY KEY,
    exam_id        INT   NOT NULL REFERENCES exams(id),
    position       INT   NOT NULL,
    text           TEXT  NOT NULL,
    options        JSONB NOT NULL,
    correct_option INT   NOT NULL,
    UNIQUE (exam_id, position)
);
CREATE TABLE IF NOT EXISTS attempts (
    id           SERIAL PRIMARY KEY,
    exam_id      INT  NOT NULL REFERENCES exams(id),
    student_id   TEXT NOT NULL,
    started_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    submitted_at TIMESTAMPTZ,
    score        INT,
    UNIQUE (exam_id, student_id)
);
CREATE TABLE IF NOT EXISTS answers (
    attempt_id  INT NOT NULL REFERENCES attempts(id),
    question_id INT NOT NULL REFERENCES questions(id),
    option      INT NOT NULL,
    saved_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (attempt_id, question_id)
);
"""

SEED_EXAMS = [
    ("MATH-2026", "Thanaweya Amma Mathematics (mock)", 60, [
        ("What is the derivative of x^2?", ["x", "2x", "x^2", "2"], 1),
        ("Solve for x: 3x + 6 = 0", ["2", "-2", "3", "-6"], 1),
        ("sin(90 deg) equals", ["0", "1", "-1", "0.5"], 1),
        ("What is log10(1000)?", ["2", "3", "10", "100"], 1),
        ("The integral of 1/x dx is", ["x", "ln|x| + C", "1/x^2", "e^x"], 1),
    ]),
    ("PHYS-2026", "Thanaweya Amma Physics (mock)", 45, [
        ("The SI unit of force is", ["Joule", "Watt", "Newton", "Pascal"], 2),
        ("Speed of light in vacuum is about", ["3x10^8 m/s", "3x10^6 m/s", "340 m/s", "9.8 m/s"], 0),
        ("Ohm's law is", ["V = IR", "P = IV", "F = ma", "E = mc^2"], 0),
    ]),
]

_schema_ready = False


def ensure_schema():
    """Create the tables and the sample exams once per process.

    Runs on the first request instead of at import, so a container whose
    database is briefly unreachable still starts and passes /api/health.
    The advisory lock stops several containers from creating the tables at
    the same moment.
    """
    global _schema_ready
    if _schema_ready:
        return
    with transaction() as cur:
        cur.execute("SELECT pg_advisory_xact_lock(7007)")
        cur.execute(SCHEMA)
        for code, title, minutes, questions in SEED_EXAMS:
            cur.execute(
                "INSERT INTO exams (code, title, duration_minutes) VALUES (%s, %s, %s) "
                "ON CONFLICT (code) DO NOTHING RETURNING id",
                (code, title, minutes),
            )
            row = cur.fetchone()
            if row is None:
                continue  # already seeded
            for position, (text, options, correct) in enumerate(questions, start=1):
                cur.execute(
                    "INSERT INTO questions (exam_id, position, text, options, correct_option) "
                    "VALUES (%s, %s, %s, %s, %s)",
                    (row[0], position, text, json.dumps(options), correct),
                )
    _schema_ready = True


_question_cache = {}  # exam_id -> {question_id: number of options}; exams never change during a session


def exam_questions(exam_id):
    if exam_id not in _question_cache:
        rows = query("SELECT id, jsonb_array_length(options) FROM questions WHERE exam_id = %s", (exam_id,))
        _question_cache[exam_id] = dict(rows)
    return _question_cache[exam_id]


# ------------------------------------------------------------------- cache --

def cache_key(attempt_id):
    return f"attempt:{attempt_id}:answers"


def cache_save(attempt_id, answers):
    """Write auto-saved answers to Redis. Returns False when Redis is unavailable."""
    if cache is None:
        return False
    try:
        pipe = cache.pipeline()
        pipe.hset(cache_key(attempt_id), mapping={str(q): o for q, o in answers.items()})
        pipe.expire(cache_key(attempt_id), CACHE_TTL_SECONDS)
        pipe.execute()
        return True
    except redis.RedisError as error:
        log.warning("cache unavailable, saving to the database instead: %s", error)
        return False


def cache_load(attempt_id):
    if cache is None:
        return {}
    try:
        return {int(q): int(o) for q, o in cache.hgetall(cache_key(attempt_id)).items()}
    except redis.RedisError as error:
        log.warning("cache unavailable while reading answers: %s", error)
        return {}


def cache_drop(attempt_id):
    if cache is None:
        return
    try:
        cache.delete(cache_key(attempt_id))
    except redis.RedisError:
        pass  # the key expires on its own


# ------------------------------------------------------------------ errors --

class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


@app.errorhandler(ApiError)
def api_error(error):
    return jsonify(error=error.message), error.status


@app.errorhandler(psycopg2.Error)
def database_error(error):
    log.error("database error: %s", str(error).strip())
    return jsonify(error="the exam database is unavailable, your answers are kept in your browser"), 503


@app.after_request
def served_by(response):
    response.headers["X-Served-By"] = HOSTNAME
    return response


# ------------------------------------------------------------------ helpers --

def body():
    data = request.get_json(silent=True)
    return data if isinstance(data, dict) else {}


def parse_answers(raw, exam_id):
    """Validate {"question_id": option_index, ...} against the exam's questions."""
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise ApiError(400, "answers must be an object of question_id: option_index")
    questions = exam_questions(exam_id)
    answers = {}
    for key, option in raw.items():
        try:
            question_id = int(key)
        except (TypeError, ValueError):
            raise ApiError(400, f"bad question id {key!r}") from None
        if question_id not in questions:
            raise ApiError(400, f"question {question_id} is not part of this exam")
        if not isinstance(option, int) or isinstance(option, bool) or not 0 <= option < questions[question_id]:
            raise ApiError(400, f"bad option for question {question_id}")
        answers[question_id] = option
    return answers


def load_attempt(cur, attempt_id, lock=False):
    cur.execute(
        "SELECT id, exam_id, student_id, started_at, submitted_at, score FROM attempts WHERE id = %s"
        + (" FOR UPDATE" if lock else ""),
        (attempt_id,),
    )
    row = cur.fetchone()
    if row is None:
        raise ApiError(404, "attempt not found")
    return dict(zip(("id", "exam_id", "student_id", "started_at", "submitted_at", "score"), row))


def db_answers(cur, attempt_id):
    cur.execute("SELECT question_id, option FROM answers WHERE attempt_id = %s", (attempt_id,))
    return dict(cur.fetchall())


def upsert_answers(cur, attempt_id, answers):
    psycopg2.extras.execute_values(
        cur,
        "INSERT INTO answers (attempt_id, question_id, option) VALUES %s "
        "ON CONFLICT (attempt_id, question_id) DO UPDATE SET option = EXCLUDED.option, saved_at = now()",
        [(attempt_id, q, o) for q, o in answers.items()],
    )


def attempt_json(attempt, answers):
    return {
        "attempt_id": attempt["id"],
        "exam_id": attempt["exam_id"],
        "student_id": attempt["student_id"],
        "started_at": attempt["started_at"].isoformat(),
        "submitted": attempt["submitted_at"] is not None,
        "submitted_at": attempt["submitted_at"].isoformat() if attempt["submitted_at"] else None,
        "score": attempt["score"],
        "answers": {str(q): o for q, o in sorted(answers.items())},
        "served_by": HOSTNAME,
    }


# ---------------------------------------------------------------- endpoints --

@app.get("/api/health")
def health():
    """Liveness: answers even when the database is down, so the load balancer
    does not kill healthy containers during a database failover."""
    return jsonify(status="ok")


@app.get("/api/ready")
def ready():
    """Readiness: checks the database (and the cache when configured). Used by smoke tests."""
    ensure_schema()
    query("SELECT 1")
    cache_status = "not configured"
    if cache is not None:
        try:
            cache.ping()
            cache_status = "ok"
        except redis.RedisError as error:
            cache_status = f"unavailable: {error}"
    return jsonify(status="ready", database="ok", cache=cache_status, version=APP_VERSION)


@app.get("/api/info")
def info():
    return jsonify(
        served_by=HOSTNAME,
        version=APP_VERSION,
        cache="redis" if cache is not None else "none (auto-saves go to PostgreSQL)",
    )


@app.get("/api/exams")
def list_exams():
    ensure_schema()
    rows = query(
        "SELECT e.id, e.code, e.title, e.duration_minutes, count(q.id) "
        "FROM exams e LEFT JOIN questions q ON q.exam_id = e.id GROUP BY e.id ORDER BY e.id"
    )
    return jsonify([
        {"id": i, "code": c, "title": t, "duration_minutes": d, "questions": n} for i, c, t, d, n in rows
    ])


@app.get("/api/exams/<int:exam_id>")
def get_exam(exam_id):
    ensure_schema()
    rows = query("SELECT code, title, duration_minutes FROM exams WHERE id = %s", (exam_id,))
    if not rows:
        raise ApiError(404, "exam not found")
    code, title, minutes = rows[0]
    questions = query(
        "SELECT id, position, text, options FROM questions WHERE exam_id = %s ORDER BY position", (exam_id,)
    )
    return jsonify(
        id=exam_id, code=code, title=title, duration_minutes=minutes,
        # correct_option is never sent to the browser
        questions=[{"id": i, "position": p, "text": t, "options": o} for i, p, t, o in questions],
    )


@app.post("/api/exams/<int:exam_id>/start")
def start_attempt(exam_id):
    """Start, or resume, a student's attempt. Calling it twice returns the same
    attempt with its saved answers, so a student whose laptop or browser crashed
    carries on where they stopped."""
    ensure_schema()
    student_id = str(body().get("student_id", "")).strip()
    if not STUDENT_ID.match(student_id):
        raise ApiError(400, "student_id must be 3 to 32 letters, digits or dashes")
    with transaction() as cur:
        cur.execute("SELECT 1 FROM exams WHERE id = %s", (exam_id,))
        if cur.fetchone() is None:
            raise ApiError(404, "exam not found")
        cur.execute(
            "INSERT INTO attempts (exam_id, student_id) VALUES (%s, %s) "
            "ON CONFLICT (exam_id, student_id) DO NOTHING RETURNING id",
            (exam_id, student_id),
        )
        created = cur.fetchone() is not None
        cur.execute("SELECT id FROM attempts WHERE exam_id = %s AND student_id = %s", (exam_id, student_id))
        attempt = load_attempt(cur, cur.fetchone()[0])
        answers = db_answers(cur, attempt["id"])
    answers.update(cache_load(attempt["id"]))
    log.info("attempt %s %s for student %s", attempt["id"], "started" if created else "resumed", student_id)
    return jsonify(attempt_json(attempt, answers) | {"resumed": not created}), 201 if created else 200


@app.get("/api/attempts/<int:attempt_id>")
def get_attempt(attempt_id):
    ensure_schema()
    with transaction() as cur:
        attempt = load_attempt(cur, attempt_id)
        answers = db_answers(cur, attempt_id)
    if attempt["submitted_at"] is None:
        answers.update(cache_load(attempt_id))
    return jsonify(attempt_json(attempt, answers))


@app.put("/api/attempts/<int:attempt_id>/answers")
def autosave(attempt_id):
    """The browser calls this every 10 seconds with the answers chosen so far."""
    ensure_schema()
    with transaction() as cur:
        attempt = load_attempt(cur, attempt_id)
    if attempt["submitted_at"] is not None:
        raise ApiError(409, "this attempt is already submitted")
    answers = parse_answers(body().get("answers"), attempt["exam_id"])
    if not answers:
        raise ApiError(400, "no answers to save")
    if cache_save(attempt_id, answers):
        store = "cache"
    else:
        with transaction() as cur:
            upsert_answers(cur, attempt_id, answers)
        store = "database"
    return jsonify(saved=len(answers), store=store, served_by=HOSTNAME)


@app.post("/api/attempts/<int:attempt_id>/submit")
def submit(attempt_id):
    """Final submit: writes every answer to PostgreSQL and scores the attempt.
    Safe to retry: a second submit returns the first result."""
    ensure_schema()
    with transaction() as cur:
        attempt = load_attempt(cur, attempt_id, lock=True)  # FOR UPDATE: two submits cannot race
        if attempt["submitted_at"] is None:
            final = parse_answers(body().get("answers"), attempt["exam_id"])
            merged = cache_load(attempt_id) | final  # what the browser sends now wins
            if merged:
                upsert_answers(cur, attempt_id, merged)
            cur.execute(
                "SELECT count(*) FILTER (WHERE a.option = q.correct_option) "
                "FROM answers a JOIN questions q ON q.id = a.question_id WHERE a.attempt_id = %s",
                (attempt_id,),
            )
            score = cur.fetchone()[0]
            cur.execute("UPDATE attempts SET submitted_at = now(), score = %s WHERE id = %s", (score, attempt_id))
            log.info("attempt %s submitted, score %s", attempt_id, score)
        attempt = load_attempt(cur, attempt_id)
        answers = db_answers(cur, attempt_id)
    cache_drop(attempt_id)
    total = len(exam_questions(attempt["exam_id"]))
    return jsonify(attempt_json(attempt, answers) | {"total_questions": total})


@app.get("/api/admin/stats")
def admin_stats():
    """For the Ministry admin role. Protected at the edge by Cloudflare Access."""
    ensure_schema()
    rows = query(
        "SELECT e.code, count(a.id), count(a.submitted_at), round(avg(a.score), 2) "
        "FROM exams e LEFT JOIN attempts a ON a.exam_id = e.id GROUP BY e.id ORDER BY e.id"
    )
    return jsonify([
        {"exam": c, "started": s, "submitted": d, "average_score": float(avg) if avg is not None else None}
        for c, s, d, avg in rows
    ])
