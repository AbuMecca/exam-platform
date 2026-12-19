#!/usr/bin/env bash
# Word doc Step 5: delete everything this project created, then prove nothing is left.
#
# Finds resources by their fixed names and Project=$PREFIX tags, so it works even if
# aws/state.env is lost, and it can be run again safely if something was still busy.
# The budget is kept (it costs nothing); pass --budget to delete it too.
source "$(dirname "$0")/common.sh"

read -r -p "Delete ALL '$PREFIX' resources in $REGION (account $ACCOUNT)? Type the prefix to confirm: " answer
[[ "$answer" == "$PREFIX" ]] || die "cancelled"

try() { "$@" >/dev/null 2>&1 || true; }   # deletions that may already be gone
VPC_ID=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$PREFIX-vpc" --query 'Vpcs[0].VpcId' --output text)

say "1. ECS service, auto scaling, cluster, task definitions"
try aws application-autoscaling deregister-scalable-target --service-namespace ecs \
  --resource-id "service/$CLUSTER/$SERVICE" --scalable-dimension ecs:service:DesiredCount
if [[ $(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].status' --output text 2>/dev/null) == ACTIVE ]]; then
  aws ecs delete-service --cluster "$CLUSTER" --service "$SERVICE" --force >/dev/null
  aws ecs wait services-inactive --cluster "$CLUSTER" --services "$SERVICE"
fi
try aws ecs delete-cluster --cluster "$CLUSTER"
for td in $(aws ecs list-task-definitions --family-prefix "$FAMILY" --query 'taskDefinitionArns' --output text); do
  try aws ecs deregister-task-definition --task-definition "$td"
done
for td in $(aws ecs list-task-definitions --family-prefix "$FAMILY" --status INACTIVE --query 'taskDefinitionArns' --output text); do
  try aws ecs delete-task-definitions --task-definitions "$td"
done
ok "ECS removed"

say "2. Load balancer, target group, certificate"
ALB=$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
if [[ -n "$ALB" && "$ALB" != None ]]; then
  aws elbv2 delete-load-balancer --load-balancer-arn "$ALB"
  aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB"
fi
TG=$(aws elbv2 describe-target-groups --names "$PREFIX-tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
[[ -n "$TG" && "$TG" != None ]] && try aws elbv2 delete-target-group --target-group-arn "$TG"
for cert in $(aws acm list-certificates --query 'CertificateSummaryList[].CertificateArn' --output text); do
  if [[ $(aws acm list-tags-for-certificate --certificate-arn "$cert" --query "Tags[?Key=='Project'].Value | [0]" --output text) == "$PREFIX" ]]; then
    sleep 10; try aws acm delete-certificate --certificate-arn "$cert"
  fi
done
ok "load balancer removed"

say "3. Database, cache, secret"
if aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1; then
  aws rds delete-db-instance --db-instance-identifier "$DB_ID" --skip-final-snapshot --delete-automated-backups >/dev/null || true
  ok "deleting $DB_ID (5-10 minutes)..."
  aws rds wait db-instance-deleted --db-instance-identifier "$DB_ID"
fi
try aws rds delete-db-subnet-group --db-subnet-group-name "$PREFIX-db-subnets"
if aws elasticache describe-cache-clusters --cache-cluster-id "$PREFIX-cache" >/dev/null 2>&1; then
  aws elasticache delete-cache-cluster --cache-cluster-id "$PREFIX-cache" >/dev/null || true
  aws elasticache wait cache-cluster-deleted --cache-cluster-id "$PREFIX-cache"
fi
try aws elasticache delete-cache-subnet-group --cache-subnet-group-name "$PREFIX-cache-subnets"
try aws secretsmanager delete-secret --secret-id "$SECRET_NAME" --force-delete-without-recovery
ok "data tier removed"

say "4. Jump server and key"
JUMPS=$(aws ec2 describe-instances --filters "Name=tag:Project,Values=$PREFIX" \
  "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text)
if [[ -n "$JUMPS" ]]; then
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --instance-ids $JUMPS >/dev/null
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $JUMPS
fi
try aws ec2 delete-key-pair --key-name "$KEY_NAME"
rm -f "$KEY_FILE"
ok "instances and key removed"

say "5. Images and logs"
for repo in frontend backend; do try aws ecr delete-repository --repository-name "$PREFIX/$repo" --force; done
try aws logs delete-log-group --log-group-name "$LOG_GROUP"
try aws logs delete-log-group --log-group-name "/aws/rds/instance/$DB_ID/postgresql"
ok "ECR and CloudWatch Logs removed"

say "6. Monitoring"
alarms=$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --query 'MetricAlarms[].AlarmName' --output text)
# shellcheck disable=SC2086
[[ -n "$alarms" ]] && try aws cloudwatch delete-alarms --alarm-names $alarms
try aws cloudwatch delete-dashboards --dashboard-names "$PREFIX-platform"
try aws sns delete-topic --topic-arn "arn:aws:sns:$REGION:$ACCOUNT:$ALARM_TOPIC"
ok "alarms, dashboard and topic removed"

say "7. Network (security groups, subnets, routes, gateway, VPC)"
if [[ -n "$VPC_ID" && "$VPC_ID" != None ]]; then
  # Load balancer and Fargate network interfaces can take a few minutes to disappear.
  for _ in $(seq 1 30); do
    [[ $(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$VPC_ID" --query 'length(NetworkInterfaces)') == 0 ]] && break
    sleep 10
  done
  # Rules point at other groups, so empty every group first, then delete them.
  for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
      --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
    perms=$(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions')
    [[ "$perms" != "[]" ]] && try aws ec2 revoke-security-group-ingress --group-id "$sg" --ip-permissions "$perms"
  done
  for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
      --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
    try aws ec2 delete-security-group --group-id "$sg"
  done
  for subnet in $(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --query 'Subnets[].SubnetId' --output text); do
    try aws ec2 delete-subnet --subnet-id "$subnet"
  done
  for rt in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
      --query 'RouteTables[?!(Associations[?Main])].RouteTableId' --output text); do
    try aws ec2 delete-route-table --route-table-id "$rt"
  done
  for igw in $(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
      --query 'InternetGateways[].InternetGatewayId' --output text); do
    try aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC_ID"
    try aws ec2 delete-internet-gateway --internet-gateway-id "$igw"
  done
  aws ec2 delete-vpc --vpc-id "$VPC_ID" || warn "VPC not deleted yet (something still uses it): run this script again in a few minutes"
fi
ok "network removed"

say "8. IAM (users, groups, policies, roles, GitHub OIDC)"
for role in frontend backend dba ops; do
  group="$PREFIX-$role"
  for user in $(aws iam get-group --group-name "$group" --query 'Users[].UserName' --output text 2>/dev/null); do
    try aws iam remove-user-from-group --group-name "$group" --user-name "$user"
    try aws iam delete-login-profile --user-name "$user"
    for key in $(aws iam list-access-keys --user-name "$user" --query 'AccessKeyMetadata[].AccessKeyId' --output text); do
      try aws iam delete-access-key --user-name "$user" --access-key-id "$key"
    done
    try aws iam delete-user --user-name "$user"
  done
  for arn in $(aws iam list-attached-group-policies --group-name "$group" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
    try aws iam detach-group-policy --group-name "$group" --policy-arn "$arn"
  done
  try aws iam delete-group --group-name "$group"
  policy="arn:aws:iam::$ACCOUNT:policy/$PREFIX-$role-policy"
  for version in $(aws iam list-policy-versions --policy-arn "$policy" --query 'Versions[?!IsDefaultVersion].VersionId' --output text 2>/dev/null); do
    try aws iam delete-policy-version --policy-arn "$policy" --version-id "$version"
  done
  try aws iam delete-policy --policy-arn "$policy"
done
rm -f "$HOME/$PREFIX-console-passwords.txt"
for r in "$EXEC_ROLE" "$DEPLOY_ROLE"; do
  for p in $(aws iam list-role-policies --role-name "$r" --query 'PolicyNames' --output text 2>/dev/null); do
    try aws iam delete-role-policy --role-name "$r" --policy-name "$p"
  done
  for arn in $(aws iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
    try aws iam detach-role-policy --role-name "$r" --policy-arn "$arn"
  done
  try aws iam delete-role --role-name "$r"
done
try aws iam delete-open-id-connect-provider \
  --open-id-connect-provider-arn "arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"
ok "IAM removed"

if [[ "${1:-}" == --budget ]]; then
  try aws budgets delete-budget --account-id "$ACCOUNT" --budget-name "$PREFIX-budget"
  ok "budget removed"
fi
: > "$STATE"

say "Proof: what is left? (screenshot this)"
left=0
check() { # check DESCRIPTION COUNT
  if [[ "$2" == 0 ]]; then printf '\033[32m  none\033[0m  %s\n' "$1"; else printf '\033[31m  %s left\033[0m  %s\n' "$2" "$1"; left=1; fi
}
check "ECS services"        "$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query "length(services[?status=='ACTIVE'])" 2>/dev/null || echo 0)"
check "load balancers"      "$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?starts_with(LoadBalancerName, '$PREFIX-')])")"
check "RDS databases"       "$(aws rds describe-db-instances --query "length(DBInstances[?DBInstanceIdentifier=='$DB_ID'])")"
check "Redis caches"        "$(aws elasticache describe-cache-clusters --query "length(CacheClusters[?CacheClusterId=='$PREFIX-cache'])")"
check "EC2 instances"      "$(aws ec2 describe-instances --filters "Name=tag:Project,Values=$PREFIX" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'length(Reservations)')"
check "VPCs"                "$(aws ec2 describe-vpcs --filters "Name=tag:Project,Values=$PREFIX" --query 'length(Vpcs)')"
check "ECR repositories"    "$(aws ecr describe-repositories --query "length(repositories[?starts_with(repositoryName, '$PREFIX/')])")"
check "secrets"             "$(aws secretsmanager list-secrets --query "length(SecretList[?Name=='$SECRET_NAME'])")"
check "IAM users"           "$(aws iam list-users --query "length(Users[?starts_with(UserName, '$PREFIX-')])")"
check "CloudWatch alarms"   "$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --query 'length(MetricAlarms)')"
echo
aws resourcegroupstaggingapi get-resources --tag-filters "Key=Project,Values=$PREFIX" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | sed 's/^/  still tagged (may lag a few minutes): /' || true
((left == 0)) && ok "everything is deleted" || warn "some resources are still there: run ./aws/99-cleanup.sh again in a few minutes"
echo "Also delete the Cloudflare DNS record, Transform Rule and WAF rules for this project (keep the zone)."
