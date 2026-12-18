#!/usr/bin/env bash
# Word doc Step 1 evidence: what each role may and may not do.
# Asks IAM's policy simulator about each user's real policies, so it works
# before the resources even exist. Screenshot the table it prints.
source "$(dirname "$0")/common.sh"

DB="arn:aws:rds:$REGION:$ACCOUNT:db:$PREFIX-db"
SECRET="arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$PREFIX/db-AbCdEf"
SVC="arn:aws:ecs:$REGION:$ACCOUNT:service/$PREFIX-cluster/$PREFIX-app"
REPO="arn:aws:ecr:$REGION:$ACCOUNT:repository/$PREFIX"
INSTANCE="arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0123456789abcdef0"
failures=0

scp_blocks=0

# check USER ACTION RESOURCE allow|deny [ROLE_TAG_OF_THE_INSTANCE]
check() {
  local user=$1 action=$2 resource=$3 expect=$4 tag=${5:-} decision by_org verdict note=""
  # The simulator also applies your organization's SCPs. It does not fill in the request's region
  # by itself, so an SCP that denies "every region except ..." would deny every check: pass it.
  local context=("ContextKeyName=aws:RequestedRegion,ContextKeyValues=$REGION,ContextKeyType=string")
  [[ -n "$tag" ]] && context+=("ContextKeyName=ec2:ResourceTag/Role,ContextKeyValues=$tag,ContextKeyType=string")
  read -r decision by_org < <(aws iam simulate-principal-policy \
    --policy-source-arn "arn:aws:iam::$ACCOUNT:user/$user" \
    --action-names "$action" --resource-arns "$resource" --context-entries "${context[@]}" \
    --query 'EvaluationResults[0].[EvalDecision, OrganizationsDecisionDetail.AllowedByOrganizations]' \
    --output text)
  if [[ ($expect == allow && $decision == allowed) || ($expect == deny && $decision != allowed) ]]; then
    verdict="\033[32mPASS\033[0m"
  else
    verdict="\033[31mFAIL\033[0m"; failures=$((failures + 1))
  fi
  if [[ $by_org == False ]]; then note="  (blocked by an SCP)"; scp_blocks=$((scp_blocks + 1)); fi
  local what=${resource##*:}
  [[ -n "$tag" ]] && what="$what (Role=$tag)"
  printf "%-20s %-34s %-34s %-6s %-13s $verdict%s\n" "$user" "$action" "${what:0:34}" "$expect" "$decision" "$note"
}

printf "\033[1m%-20s %-34s %-34s %-6s %-13s %s\033[0m\n" USER ACTION RESOURCE WANT DECISION RESULT

check "$PREFIX-frontend-dev" ecr:PutImage            "$REPO/frontend" allow
check "$PREFIX-frontend-dev" ecr:PutImage            "$REPO/backend"  deny
check "$PREFIX-frontend-dev" rds:StopDBInstance      "$DB"            deny
check "$PREFIX-frontend-dev" secretsmanager:GetSecretValue "$SECRET"  deny
echo
check "$PREFIX-backend-dev"  ecr:PutImage            "$REPO/backend"  allow
check "$PREFIX-backend-dev"  ecs:UpdateService       "$SVC"           allow
check "$PREFIX-backend-dev"  ecr:PutImage            "$REPO/frontend" deny
check "$PREFIX-backend-dev"  rds:RebootDBInstance    "$DB"            deny
check "$PREFIX-backend-dev"  secretsmanager:GetSecretValue "$SECRET"  deny
echo
check "$PREFIX-dba"          rds:RebootDBInstance    "$DB"            allow
check "$PREFIX-dba"          secretsmanager:GetSecretValue "$SECRET"  allow
check "$PREFIX-dba"          ec2:StopInstances       "$INSTANCE"      allow jump
check "$PREFIX-dba"          ec2:StopInstances       "$INSTANCE"      deny  app
check "$PREFIX-dba"          ecs:UpdateService       "$SVC"           deny
check "$PREFIX-dba"          ecr:PutImage            "$REPO/backend"  deny
echo
check "$PREFIX-ops-admin"    ecs:UpdateService       "$SVC"           allow
check "$PREFIX-ops-admin"    cloudwatch:PutMetricAlarm "*"            allow
check "$PREFIX-ops-admin"    secretsmanager:GetSecretValue "$SECRET"  deny
check "$PREFIX-ops-admin"    rds:DeleteDBInstance    "$DB"            deny
check "$PREFIX-ops-admin"    ecr:PutImage            "$REPO/backend"  deny

echo
if ((scp_blocks)); then
  warn "$scp_blocks check(s) were denied by your organization's SCP, not by these policies."
  warn "Show the console test instead (sign in as a role user and try an allowed and a denied action),"
  warn "and say in the report that the account's SCP limits what the simulator can show."
fi
if ((failures)); then die "$failures check(s) did not match the intended permissions"; fi
ok "every role can do its own job and nothing else"
echo "Also show it for real: sign in as $PREFIX-frontend-dev in a private window and try RDS -> $PREFIX-db -> Actions -> Stop (access denied)."
