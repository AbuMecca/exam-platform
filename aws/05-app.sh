#!/usr/bin/env bash
# Word doc Step 2d: the Client and Server tiers on ECS Fargate (PaaS containers) behind a load balancer.
#
#   ECR      two image repositories: $PREFIX/frontend (nginx + exam page) and $PREFIX/backend (exam API)
#   ECS      cluster $CLUSTER, service $SERVICE: $DESIRED_TASKS stateless copies spread over 2 AZs,
#            rolling deploys with automatic rollback (circuit breaker)
#   ALB      $PREFIX-alb -> target group $PREFIX-tg, health check /api/health
#   Scaling  target tracking on CPU 50% (min $DESIRED_TASKS, max 6) + a scheduled "pre-warm before the exam" action
#   Logs     CloudWatch Logs $LOG_GROUP, Container Insights metrics
source "$(dirname "$0")/common.sh"
need VPC_ID PUBLIC_SUBNET_1 PUBLIC_SUBNET_2 ALB_SG APP_SG SECRET_ARN
command -v docker >/dev/null || die "docker is missing: run this in AWS CloudShell"

REGISTRY="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
TAG=$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo v1)

say "ECR repositories (scan on push, immutable tags)"
for repo in frontend backend; do
  if ! aws ecr describe-repositories --repository-names "$PREFIX/$repo" >/dev/null 2>&1; then
    aws ecr create-repository --repository-name "$PREFIX/$repo" --image-scanning-configuration scanOnPush=true \
      --image-tag-mutability IMMUTABLE --tags "Key=Project,Value=$PREFIX" >/dev/null
  fi
  ok "$REGISTRY/$PREFIX/$repo"
done

say "Build and push the first images (tag $TAG); after this GitHub Actions does it"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
for repo in backend frontend; do
  image="$REGISTRY/$PREFIX/$repo:$TAG"
  if aws ecr describe-images --repository-name "$PREFIX/$repo" --image-ids "imageTag=$TAG" >/dev/null 2>&1; then
    ok "$image already pushed"
    continue
  fi
  docker build -q -t "$image" --build-arg "APP_VERSION=$TAG" "$ROOT/$repo" >/dev/null
  docker push -q "$image" >/dev/null
  ok "pushed $image"
done

say "CloudWatch log group $LOG_GROUP (7 days)"
aws logs create-log-group --log-group-name "$LOG_GROUP" --tags "Project=$PREFIX" 2>/dev/null || true
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7
ok "$LOG_GROUP"

say "Task execution role $EXEC_ROLE (pull images, write logs, read only the DB secret)"
if ! aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$EXEC_ROLE" --tags "Key=Project,Value=$PREFIX" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  sleep 10 # let IAM propagate before ECS uses the role
fi
aws iam attach-role-policy --role-name "$EXEC_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam put-role-policy --role-name "$EXEC_ROLE" --policy-name read-db-secret --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"secretsmanager:GetSecretValue\",\"Resource\":\"$SECRET_ARN\"}]}"
EXEC_ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$EXEC_ROLE"
ok "$EXEC_ROLE_ARN"

say "Task definition $FAMILY (frontend + backend containers in one task)"
backend_env='[]'
[[ -n "${CACHE_HOST:-}" ]] && backend_env="[{\"name\":\"REDIS_URL\",\"value\":\"redis://$CACHE_HOST:6379/0\"}]"
taskdef=$(mktemp)
jq -n \
  --arg family "$FAMILY" --arg exec "$EXEC_ROLE_ARN" --arg secret "$SECRET_ARN" \
  --arg backend "$REGISTRY/$PREFIX/backend:$TAG" --arg frontend "$REGISTRY/$PREFIX/frontend:$TAG" \
  --arg logs "$LOG_GROUP" --arg region "$REGION" --argjson benv "$backend_env" '{
  family: $family,
  requiresCompatibilities: ["FARGATE"],
  networkMode: "awsvpc",
  cpu: "256",
  memory: "512",
  runtimePlatform: {operatingSystemFamily: "LINUX", cpuArchitecture: "X86_64"},
  executionRoleArn: $exec,
  containerDefinitions: [
    {
      name: "backend",
      image: $backend,
      essential: true,
      environment: $benv,
      secrets: [{name: "DATABASE_URL", valueFrom: $secret}],
      healthCheck: {
        command: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:8000/api/health\", timeout=2)"],
        interval: 10, timeout: 3, retries: 3, startPeriod: 10
      },
      logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": $logs, "awslogs-region": $region, "awslogs-stream-prefix": "backend"}}
    },
    {
      name: "frontend",
      image: $frontend,
      essential: true,
      portMappings: [{containerPort: 80, protocol: "tcp"}],
      environment: [{name: "BACKEND_URL", value: "http://localhost:8000"}],
      dependsOn: [{containerName: "backend", condition: "HEALTHY"}],
      logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": $logs, "awslogs-region": $region, "awslogs-stream-prefix": "frontend"}}
    }
  ]
}' > "$taskdef"
TASKDEF_ARN=$(aws ecs register-task-definition --cli-input-json "file://$taskdef" \
  --tags "key=Project,value=$PREFIX" --query taskDefinition.taskDefinitionArn --output text)
rm -f "$taskdef"
ok "$TASKDEF_ARN"

say "Target group and load balancer"
if ! TG_ARN=$(aws elbv2 describe-target-groups --names "$PREFIX-tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null); then
  TG_ARN=$(aws elbv2 create-target-group --name "$PREFIX-tg" --protocol HTTP --port 80 --vpc-id "$VPC_ID" \
    --target-type ip --health-check-path /api/health --health-check-interval-seconds 10 \
    --healthy-threshold-count 2 --unhealthy-threshold-count 3 --tags "Key=Project,Value=$PREFIX" \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
  aws elbv2 modify-target-group-attributes --target-group-arn "$TG_ARN" \
    --attributes Key=deregistration_delay.timeout_seconds,Value=30 >/dev/null
fi
save TG_ARN "$TG_ARN"
ok "target group $PREFIX-tg"

if ! ALB_ARN=$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null); then
  ALB_ARN=$(aws elbv2 create-load-balancer --name "$PREFIX-alb" --type application --scheme internet-facing \
    --subnets "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2" --security-groups "$ALB_SG" \
    --tags "Key=Project,Value=$PREFIX" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$ALB_ARN" \
    --attributes Key=routing.http.drop_invalid_header_fields.enabled,Value=true >/dev/null
  ok "creating $PREFIX-alb, waiting until it is active..."
  aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"
fi
save ALB_ARN "$ALB_ARN"
save ALB_DNS "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)"
if [[ $(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'length(Listeners)') == 0 ]]; then
  aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$TG_ARN" >/dev/null
fi
ok "load balancer http://$ALB_DNS"

say "ECS cluster $CLUSTER (Fargate, Container Insights on)"
aws ecs create-cluster --cluster-name "$CLUSTER" --settings name=containerInsights,value=enabled \
  --tags "key=Project,value=$PREFIX" >/dev/null
ok "$CLUSTER"

say "ECS service $SERVICE ($DESIRED_TASKS tasks)"
status=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].status' --output text 2>/dev/null || echo NONE)
if [[ "$status" == ACTIVE ]]; then
  aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$TASKDEF_ARN" >/dev/null
else
  aws ecs create-service --cluster "$CLUSTER" --service-name "$SERVICE" --task-definition "$TASKDEF_ARN" \
    --desired-count "$DESIRED_TASKS" --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$PUBLIC_SUBNET_1,$PUBLIC_SUBNET_2],securityGroups=[$APP_SG],assignPublicIp=ENABLED}" \
    --load-balancers "targetGroupArn=$TG_ARN,containerName=frontend,containerPort=80" \
    --health-check-grace-period-seconds 30 \
    --deployment-configuration "deploymentCircuitBreaker={enable=true,rollback=true},maximumPercent=200,minimumHealthyPercent=100" \
    --propagate-tags SERVICE --tags "key=Project,value=$PREFIX" >/dev/null
fi
ok "waiting until the tasks are healthy (2-5 minutes)..."
aws ecs wait services-stable --cluster "$CLUSTER" --services "$SERVICE"
ok "service is stable"

say "Auto scaling: CPU target 50%, and pre-warm before the exam"
RESOURCE="service/$CLUSTER/$SERVICE"
scaling=(--service-namespace ecs --resource-id "$RESOURCE" --scalable-dimension ecs:service:DesiredCount)
if aws application-autoscaling register-scalable-target "${scaling[@]}" --min-capacity "$DESIRED_TASKS" --max-capacity 6; then
  aws application-autoscaling put-scaling-policy "${scaling[@]}" --policy-name "$PREFIX-cpu-50" \
    --policy-type TargetTrackingScaling --target-tracking-scaling-policy-configuration \
    '{"TargetValue":50.0,"PredefinedMetricSpecification":{"PredefinedMetricType":"ECSServiceAverageCPUUtilization"},"ScaleOutCooldown":60,"ScaleInCooldown":120}' >/dev/null
  # Exams start at the same minute nationwide: add capacity 15 minutes before, remove it after.
  aws application-autoscaling put-scheduled-action "${scaling[@]}" --scheduled-action-name "$PREFIX-prewarm-before-exam" \
    --schedule "cron(45 8 ? * SUN *)" --timezone Africa/Cairo --scalable-target-action MinCapacity=4,MaxCapacity=6
  aws application-autoscaling put-scheduled-action "${scaling[@]}" --scheduled-action-name "$PREFIX-scale-down-after-exam" \
    --schedule "cron(0 12 ? * SUN *)" --timezone Africa/Cairo --scalable-target-action "MinCapacity=$DESIRED_TASKS,MaxCapacity=6"
  ok "min $DESIRED_TASKS, max 6, target CPU 50%; pre-warm to 4 every Sunday 08:45 Cairo time"
else
  warn "auto scaling could not be set up; the service still runs $DESIRED_TASKS tasks"
fi

say "Smoke test through the load balancer"
bash "$ROOT/scripts/smoke.sh" "http://$ALB_DNS" "$TAG"

cat <<EOF

Open in a browser: http://$ALB_DNS
Screenshots: ECS -> $CLUSTER -> $SERVICE (Tasks: $DESIRED_TASKS running), Target group $PREFIX-tg (healthy targets),
             the exam page, and this smoke test output.
Next: ./aws/05b-connectivity-test.sh
EOF
