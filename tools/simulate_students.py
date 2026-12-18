#!/usr/bin/env python3
"""Safe test traffic: N students take an exam at the same time.

Each student starts an exam, auto-saves 3 times, then submits. Prints how many
requests worked, response times, and which app copies (ECS tasks) answered,
which shows the load balancer spreading students over the copies.

  python3 tools/simulate_students.py http://<ALB DNS name> --students 60 --concurrency 6

Small and polite on purpose: it is a monitoring demo, not a load or DDoS test.
Standard library only, so it runs in CloudShell as is.
"""

import argparse
import json
import random
import ssl
import statistics
import time
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor


def make_caller(base, headers, insecure):
    context = ssl._create_unverified_context() if insecure else None

    def call(method, path, data=None):
        request = urllib.request.Request(
            base + path, method=method,
            data=json.dumps(data).encode() if data is not None else None,
            headers={"Content-Type": "application/json", "User-Agent": "exam-traffic-simulator", **headers},
        )
        started = time.perf_counter()
        try:
            with urllib.request.urlopen(request, timeout=10, context=context) as response:
                body = json.loads(response.read() or b"{}")
                return response.status, body, response.headers.get("X-Served-By"), time.perf_counter() - started
        except urllib.error.HTTPError as error:
            return error.code, {}, error.headers.get("X-Served-By"), time.perf_counter() - started
        except (urllib.error.URLError, TimeoutError) as error:
            return f"error: {error}", {}, None, time.perf_counter() - started

    return call


def student(call, number, exam, pause):
    results = []

    def record(outcome):
        results.append(outcome)
        return outcome

    status, attempt, _, _ = record(call("POST", f"/api/exams/{exam['id']}/start", {"student_id": f"sim-{number:05d}"}))
    if status not in (200, 201):
        return results
    answers = {}
    for _ in range(3):
        time.sleep(pause)
        question = random.choice(exam["questions"])
        answers[str(question["id"])] = random.randrange(len(question["options"]))
        record(call("PUT", f"/api/attempts/{attempt['attempt_id']}/answers", {"answers": answers}))
    record(call("POST", f"/api/attempts/{attempt['attempt_id']}/submit", {"answers": answers}))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("url", help="base URL, e.g. http://exam-alb-123.eu-north-1.elb.amazonaws.com")
    parser.add_argument("--students", type=int, default=60)
    parser.add_argument("--concurrency", type=int, default=6, help="students at the same time (max 20)")
    parser.add_argument("--pause", type=float, default=0.5, help="seconds between a student's auto-saves")
    parser.add_argument("--origin-secret", help="send X-Origin-Secret (calling the ALB behind the origin lock)")
    parser.add_argument("--insecure", action="store_true", help="accept the Cloudflare origin certificate")
    args = parser.parse_args()

    headers = {"X-Origin-Secret": args.origin_secret} if args.origin_secret else {}
    call = make_caller(args.url.rstrip("/"), headers, args.insecure)
    status, exams, _, _ = call("GET", "/api/exams")
    if status != 200 or not exams:
        raise SystemExit(f"cannot list exams at {args.url}: {status}")
    _, exam, _, _ = call("GET", f"/api/exams/{exams[0]['id']}")

    run_id = random.randrange(10_000, 99_999) * 100_000  # new student IDs every run
    print(f"{args.students} students, {min(args.concurrency, 20)} at a time, exam {exam['code']} ...")
    started = time.time()
    with ThreadPoolExecutor(max_workers=min(args.concurrency, 20)) as pool:
        runs = list(pool.map(lambda n: student(call, run_id + n, exam, args.pause), range(args.students)))
    elapsed = time.time() - started

    outcomes = [outcome for run in runs for outcome in run]
    statuses = Counter(str(status) for status, _, _, _ in outcomes)
    served_by = Counter(host for _, _, host, _ in outcomes if host)
    times = sorted(seconds for _, _, _, seconds in outcomes)
    p90 = times[int(len(times) * 0.9) - 1] if times else 0

    print(f"\n{len(outcomes)} requests in {elapsed:.1f} s ({len(outcomes) / elapsed:.1f} per second)")
    print("HTTP status:   " + ", ".join(f"{code} x{count}" for code, count in sorted(statuses.items())))
    print(f"Response time: median {statistics.median(times) * 1000:.0f} ms, p90 {p90 * 1000:.0f} ms")
    print("Answered by:   " + ", ".join(f"{host} x{count}" for host, count in served_by.most_common()))


if __name__ == "__main__":
    main()
