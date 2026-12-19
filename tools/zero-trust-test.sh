#!/usr/bin/env bash
# Word doc Step 4 evidence: is each Cloudflare protection active? Safe, tiny requests only.
#   ./tools/zero-trust-test.sh exam.your-domain.example [ALB_DNS_NAME]
set -uo pipefail
HOST=${1:?usage: zero-trust-test.sh HOSTNAME [ALB_DNS_NAME]}
ALB=${2:-}
BROWSER_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
failures=0

code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 -A "$BROWSER_UA" "$@"; }
expect() { # expect "WANTED CODES" GOT DESCRIPTION
  if [[ " $1 " == *" $2 "* ]]; then printf '\033[32mPASS\033[0m'; else printf '\033[31mFAIL\033[0m'; failures=$((failures + 1)); fi
  printf '  %-60s got %-4s want %s\n' "$3" "$2" "$1"
}

echo "== Traffic goes through Cloudflare (TLS, proxy)"
expect "200" "$(code "https://$HOST/api/health")" "normal request over HTTPS"
expect "301 308" "$(code "http://$HOST/")" "plain HTTP is redirected to HTTPS"
ray=$(curl -s -A "$BROWSER_UA" "https://$HOST/whoami" | sed -n 's/.*"cf_ray":"\([^"]*\)".*/\1/p')
expect "yes" "$([[ -n "$ray" ]] && echo yes || echo no)" "origin sees a Cloudflare Ray ID ($ray)"

echo "== WAF custom rules"
expect "403" "$(code "https://$HOST/api/exams?id=1%27%20UNION%20SELECT%20password%20FROM%20users")" "SQL injection in the query string"
expect "403" "$(code "https://$HOST/api/exams?q=%3Cscript%3Ealert(1)%3C/script%3E")" "XSS in the query string"
expect "403" "$(code "https://$HOST/?file=../../etc/passwd")" "path traversal"
expect "403" "$(curl -s -o /dev/null -w '%{http_code}' -A "sqlmap/1.8" "https://$HOST/api/exams")" "scanner user agent (sqlmap)"

echo "== Zero Trust access to the admin API"
expect "302 403" "$(code "https://$HOST/api/admin/stats")" "/api/admin without a Cloudflare Access login"

echo "== Rate limiting (12 exam starts in a few seconds from one IP)"
# One connection for the whole burst: Cloudflare counts it on one server, so the limit shows at once.
burst=()
for _ in $(seq 1 12); do burst+=(-o /dev/null "https://$HOST/api/exams/1/start"); done
codes=$(curl -s -w '%{http_code} ' --max-time 10 -A "$BROWSER_UA" -X POST -H 'Content-Type: application/json' \
  -d '{"student_id":"ratetest"}' "${burst[@]}")
echo "      codes: $codes"
expect "yes" "$([[ "$codes" == *429* ]] && echo yes || echo no)" "the burst is cut off with HTTP 429"

if [[ -n "$ALB" ]]; then
  echo "== Origin lock: skipping Cloudflare does not work"
  expect "403" "$(code -k "https://$ALB/api/health")" "straight to the load balancer, no secret header"
  expect "000" "$(code "http://$ALB/api/health")" "plain HTTP to the load balancer (port closed)"
fi

echo
((failures == 0)) && echo "All protections answered as expected." || echo "$failures check(s) did not match: look at Cloudflare -> Security -> Events."
