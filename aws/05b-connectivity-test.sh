#!/usr/bin/env bash
# Word doc Step 2 evidence: who can reach what.
#   From the internet (this CloudShell): the load balancer YES, the app tasks NO, the database NO.
#   From the jump server:                the app tasks YES, the database YES (and Redis if enabled).
source "$(dirname "$0")/common.sh"
need ALB_DNS JUMP_IP DB_HOST
failures=0

result() { # result WANT GOT DESCRIPTION
  if [[ "$1" == "$2" ]]; then printf '\033[32mPASS\033[0m'; else printf '\033[31mFAIL\033[0m'; failures=$((failures + 1)); fi
  printf '  %-62s expected %-9s got %s\n' "$3" "$1" "$2"
}
reach() { # reach HOST PORT -> "reachable" or "blocked" (from here)
  if timeout 5 bash -c "</dev/tcp/$1/$2" 2>/dev/null; then echo reachable; else echo blocked; fi
}
jump() { ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ec2-user@$JUMP_IP" "$@"; }

TASK=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --query 'taskArns[0]' --output text)
ENI=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" \
  --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value | [0]" --output text)
read -r TASK_PRIVATE TASK_PUBLIC < <(aws ec2 describe-network-interfaces --network-interface-ids "$ENI" \
  --query 'NetworkInterfaces[0].[PrivateIpAddress, Association.PublicIp]' --output text)

say "From the internet (this CloudShell, $(curl -s https://checkip.amazonaws.com))"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$ALB_DNS/api/health" || true)
result 200 "$code" "load balancer http://$ALB_DNS/api/health"
result blocked "$(reach "$TASK_PUBLIC" 80)" "app task directly, $TASK_PUBLIC:80 (app-sg only trusts the ALB)"
result blocked "$(reach "$DB_HOST" 5432)" "database $DB_HOST:5432 (private subnet)"

say "From the jump server ($JUMP_IP)"
code=$(jump "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://$TASK_PRIVATE/api/health" || echo none)
result 200 "$code" "app task by private IP, http://$TASK_PRIVATE/api/health"
got=$(jump "timeout 5 bash -c '</dev/tcp/$DB_HOST/5432' && echo reachable || echo blocked")
result reachable "$got" "database $DB_HOST:5432"
if [[ -n "${CACHE_HOST:-}" ]]; then
  got=$(jump "redis6-cli -h $CACHE_HOST ping 2>/dev/null || echo blocked")
  result PONG "$got" "Redis $CACHE_HOST:6379"
fi

say "SQL through the jump server"
bash "$ROOT/tools/db-via-jump.sh" "SELECT e.code, count(a.id) AS attempts FROM exams e LEFT JOIN attempts a ON a.exam_id = e.id GROUP BY e.code;"

echo
((failures == 0)) || die "$failures connectivity check(s) failed"
ok "network isolation works as designed"
