#!/usr/bin/env bash
# Smoke test: is the platform up, and can a student take an exam end to end?
#
#   ./scripts/smoke.sh http://localhost:8080              # local Compose
#   ./scripts/smoke.sh https://exam.example.com abc1234   # live, and check the version
#
# Optional environment:
#   ORIGIN_SECRET=...   sent as X-Origin-Secret (to test the ALB directly behind origin lock)
#   SMOKE_INSECURE=1    accept the Cloudflare origin certificate when calling the ALB directly
set -euo pipefail

BASE=${1:?usage: smoke.sh BASE_URL [EXPECTED_VERSION]}
BASE=${BASE%/}
EXPECTED_VERSION=${2:-}

CURL=(curl -sS --max-time 10 -H "User-Agent: exam-smoke-test")
[[ -n "${ORIGIN_SECRET:-}" ]] && CURL+=(-H "X-Origin-Secret: $ORIGIN_SECRET")
[[ "${SMOKE_INSECURE:-}" == 1 ]] && CURL+=(--insecure)

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# call METHOD PATH [JSON]  -> prints the body, fails on a non-2xx status
call() {
  local method=$1 path=$2 data=${3:-} out status
  out=$(mktemp)
  if [[ -n "$data" ]]; then
    status=$("${CURL[@]}" -o "$out" -w '%{http_code}' -X "$method" -H 'Content-Type: application/json' -d "$data" "$BASE$path") || status=000
  else
    status=$("${CURL[@]}" -o "$out" -w '%{http_code}' -X "$method" "$BASE$path") || status=000
  fi
  if [[ "$status" != 2* ]]; then
    echo "  $method $path -> HTTP $status: $(head -c 300 "$out")" >&2
    rm -f "$out"
    return 1
  fi
  cat "$out"
  rm -f "$out"
}

# 1. Liveness and readiness (retry: a fresh deploy may still be starting)
for attempt in $(seq 1 12); do
  if ready=$(call GET /api/ready 2>/dev/null); then break; fi
  [[ $attempt == 12 ]] && { call GET /api/ready >/dev/null || true; fail "/api/ready never answered"; }
  sleep 5
done
call GET /api/health >/dev/null || fail "/api/health"
pass "health and ready: $(echo "$ready" | jq -c '{database, cache, version}')"

# 2. The new version is the one serving traffic
if [[ -n "$EXPECTED_VERSION" ]]; then
  for attempt in $(seq 1 12); do
    version=$(call GET /api/info | jq -r .version) || version=unreachable
    [[ "$version" == "$EXPECTED_VERSION" ]] && break
    [[ $attempt == 12 ]] && fail "live version is $version, expected $EXPECTED_VERSION"
    sleep 5
  done
  pass "live version is $version"
fi

# 3. A student takes an exam: start -> auto-save -> resume -> submit
exam=$(call GET /api/exams | jq -r '.[0].id') || fail "list exams"
[[ "$exam" =~ ^[0-9]+$ ]] || fail "no exams returned"
question=$(call GET "/api/exams/$exam" | jq -r '.questions[0].id') || fail "get exam"
student="smoke-$(date +%s)-$RANDOM"
attempt=$(call POST "/api/exams/$exam/start" "{\"student_id\":\"$student\"}" | jq -r .attempt_id) || fail "start exam"
pass "started attempt $attempt for $student"

saved=$(call PUT "/api/attempts/$attempt/answers" "{\"answers\":{\"$question\":1}}") || fail "auto-save"
pass "auto-save: $(echo "$saved" | jq -c '{saved, store, served_by}')"

resumed=$(call POST "/api/exams/$exam/start" "{\"student_id\":\"$student\"}" | jq -r ".answers[\"$question\"]") || fail "resume"
[[ "$resumed" == 1 ]] || fail "resume lost the saved answer"
pass "resume keeps the saved answer"

result=$(call POST "/api/attempts/$attempt/submit" '{"answers":{}}') || fail "submit"
[[ $(echo "$result" | jq -r .submitted) == true ]] || fail "submit did not complete"
pass "submitted, score $(echo "$result" | jq -r '"\(.score)/\(.total_questions)"')"

echo "All smoke tests passed against $BASE"
