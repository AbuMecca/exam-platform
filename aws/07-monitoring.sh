#!/usr/bin/env bash
# Word doc Step 5 setup: alarms that email the team, and one dashboard for the whole platform.
source "$(dirname "$0")/common.sh"
need ALB_ARN TG_ARN

LB_DIM=${ALB_ARN#*:loadbalancer/}   # app/exam-alb/123...
TG_DIM=${TG_ARN##*:}                # targetgroup/exam-tg/456...

say "SNS topic $ALARM_TOPIC -> $ALERT_EMAIL"
TOPIC_ARN=$(aws sns create-topic --name "$ALARM_TOPIC" --tags "Key=Project,Value=$PREFIX" --query TopicArn --output text)
save TOPIC_ARN "$TOPIC_ARN"
if [[ $(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" \
      --query "length(Subscriptions[?Endpoint=='$ALERT_EMAIL'])") == 0 ]]; then
  aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email --notification-endpoint "$ALERT_EMAIL" >/dev/null
  warn "open the email AWS just sent to $ALERT_EMAIL and click Confirm subscription"
fi
ok "$TOPIC_ARN"

# alarm NAME DESCRIPTION NAMESPACE METRIC STAT THRESHOLD OPERATOR PERIODS DIMENSIONS...
alarm() {
  local name=$1 description=$2 namespace=$3 metric=$4 stat=$5 threshold=$6 operator=$7 periods=$8
  shift 8
  local statistic=(--statistic "$stat")
  [[ "$stat" == p* ]] && statistic=(--extended-statistic "$stat")
  aws cloudwatch put-metric-alarm --alarm-name "$PREFIX-$name" --alarm-description "$description" \
    --namespace "$namespace" --metric-name "$metric" "${statistic[@]}" --period 60 \
    --evaluation-periods "$periods" --threshold "$threshold" --comparison-operator "$operator" \
    --treat-missing-data notBreaching --dimensions "$@" \
    --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" --tags "Key=Project,Value=$PREFIX"
  ok "alarm $PREFIX-$name"
}

say "CloudWatch alarms"
alarm alb-5xx "Exam API returned 5 or more server errors in a minute" \
  AWS/ApplicationELB HTTPCode_Target_5XX_Count Sum 5 GreaterThanOrEqualToThreshold 1 "Name=LoadBalancer,Value=$LB_DIM"
alarm unhealthy-targets "A copy of the exam app is failing its health check" \
  AWS/ApplicationELB UnHealthyHostCount Maximum 1 GreaterThanOrEqualToThreshold 2 \
  "Name=LoadBalancer,Value=$LB_DIM" "Name=TargetGroup,Value=$TG_DIM"
alarm slow-responses "90% of requests should finish within 1 second" \
  AWS/ApplicationELB TargetResponseTime p90 1 GreaterThanThreshold 3 "Name=LoadBalancer,Value=$LB_DIM"
alarm app-cpu-high "Exam app CPU above 80%: auto scaling should be adding tasks" \
  AWS/ECS CPUUtilization Average 80 GreaterThanThreshold 3 "Name=ClusterName,Value=$CLUSTER" "Name=ServiceName,Value=$SERVICE"
alarm db-cpu-high "Exam database CPU above 80%" \
  AWS/RDS CPUUtilization Average 80 GreaterThanThreshold 5 "Name=DBInstanceIdentifier,Value=$DB_ID"
alarm db-low-storage "Exam database has less than 2 GB free" \
  AWS/RDS FreeStorageSpace Minimum 2000000000 LessThanThreshold 1 "Name=DBInstanceIdentifier,Value=$DB_ID"

say "Dashboard $PREFIX-platform"
body=$(jq -n --arg r "$REGION" --arg lb "$LB_DIM" --arg tg "$TG_DIM" --arg c "$CLUSTER" --arg s "$SERVICE" \
  --arg db "$DB_ID" --arg logs "$LOG_GROUP" '
  def w(x; y; title; metrics; stat): {type: "metric", x: x, y: y, width: 8, height: 6,
    properties: {title: title, region: $r, stat: stat, period: 60, view: "timeSeries", metrics: metrics}};
  {widgets: [
    w(0; 0; "Requests per minute (load balancer)"; [["AWS/ApplicationELB", "RequestCount", "LoadBalancer", $lb]]; "Sum"),
    w(8; 0; "Errors per minute"; [["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", $lb],
                                  [".", "HTTPCode_Target_4XX_Count", ".", "."]]; "Sum"),
    w(16; 0; "Response time p90 (seconds)"; [["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", $lb]]; "p90"),
    w(0; 6; "Healthy app copies"; [["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", $tg, "LoadBalancer", $lb],
                                   [".", "UnHealthyHostCount", ".", ".", ".", "."]]; "Maximum"),
    w(8; 6; "App CPU and memory %"; [["AWS/ECS", "CPUUtilization", "ClusterName", $c, "ServiceName", $s],
                                     [".", "MemoryUtilization", ".", ".", ".", "."]]; "Average"),
    w(16; 6; "Database CPU % and connections"; [["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", $db],
                                               [".", "DatabaseConnections", ".", "."]]; "Average"),
    {type: "log", x: 0, y: 12, width: 24, height: 6, properties: {
      title: "Exam API events (starts, resumes, submits, errors)", region: $r, view: "table",
      query: ("SOURCE \u0027" + $logs + "\u0027 | fields @timestamp, @logStream, @message | filter @message like /attempt|ERROR|WARNING/ | sort @timestamp desc | limit 50")}}
  ]}')
aws cloudwatch put-dashboard --dashboard-name "$PREFIX-platform" --dashboard-body "$body" >/dev/null
ok "https://$REGION.console.aws.amazon.com/cloudwatch/home?region=$REGION#dashboards/dashboard/$PREFIX-platform"

cat <<EOF

Next: send safe test traffic, then screenshot the dashboard, the alarms list and the log group:
  python3 tools/simulate_students.py http://$ALB_DNS --students 60 --concurrency 6
EOF
