#!/usr/bin/env bash
# Word doc evidence: design for failure / failure recovery.
#
# Kills one of the running exam app copies while a student keeps sending requests.
# Expected: the other copy keeps answering (no or almost no errors), and ECS starts a
# replacement by itself within about a minute.
source "$(dirname "$0")/common.sh"
need ALB_DNS
URL=${1:-http://$ALB_DNS}
CURL_EXTRA=()
[[ -n "${ORIGIN_SECRET:-}" ]] && CURL_EXTRA=(-k -H "X-Origin-Secret: $ORIGIN_SECRET")

say "Before"
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].{desired:desiredCount,running:runningCount}' --output table
VICTIM=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --query 'taskArns[0]' --output text)

say "Stopping task ${VICTIM##*/} (simulated crash) while requests keep coming"
aws ecs stop-task --cluster "$CLUSTER" --task "$VICTIM" --reason "Failure test: simulated crash" >/dev/null
ok=0 failed=0
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${CURL_EXTRA[@]}" "$URL/api/health" || true)
  if [[ "$code" == 200 ]]; then ok=$((ok + 1)); printf '\033[32m.\033[0m'; else failed=$((failed + 1)); printf '\033[31mx\033[0m'; fi
  sleep 1
done
echo
echo "During the failure: $ok requests OK, $failed failed (out of 90, one per second)"

say "ECS replaced the task by itself"
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].events[0:5].[createdAt,message]' --output table
aws ecs wait services-stable --cluster "$CLUSTER" --services "$SERVICE"
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].{desired:desiredCount,running:runningCount}' --output table
ok "back to full capacity. Screenshot this output and the dashboard's 'Healthy app copies' graph."
