#!/usr/bin/env bash
# Word doc Step 2b: the "persistent exam vault".
#
#   RDS PostgreSQL in the private subnets: no public IP, encrypted at rest,
#   automated backups (point-in-time recovery). Single-AZ to save lab credit;
#   the production design on the slides is Multi-AZ.
#   The connection string lives only in Secrets Manager ($SECRET_NAME); ECS
#   injects it into the app at start-up, and only the DBA role can read it.
#
#   ENABLE_CACHE=yes in config.env also creates an ElastiCache Redis node.
source "$(dirname "$0")/common.sh"
need VPC_ID PRIVATE_SUBNET_1 PRIVATE_SUBNET_2 DB_SG CACHE_SG

say "Database subnet group (private subnets only)"
if ! aws rds describe-db-subnet-groups --db-subnet-group-name "$PREFIX-db-subnets" >/dev/null 2>&1; then
  aws rds create-db-subnet-group --db-subnet-group-name "$PREFIX-db-subnets" \
    --db-subnet-group-description "Private subnets for the exam database" \
    --subnet-ids "$PRIVATE_SUBNET_1" "$PRIVATE_SUBNET_2" --tags "Key=Project,Value=$PREFIX" >/dev/null
fi
ok "$PREFIX-db-subnets"

say "RDS PostgreSQL $DB_ID ($DB_CLASS)"
if aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1; then
  ok "already exists"
  aws secretsmanager describe-secret --secret-id "$SECRET_NAME" >/dev/null 2>&1 \
    || die "$DB_ID exists but the secret $SECRET_NAME does not: delete the database (99-cleanup.sh) and run this again"
else
  # Letters and digits only, so it is safe inside a URL. The password goes into Secrets Manager before the
  # database exists, so nothing is lost if CloudShell disconnects during the wait below; the host is filled in after.
  DB_PASSWORD=$(openssl rand -hex 20)
  url="postgresql://exam:$DB_PASSWORD@PENDING:5432/exam?sslmode=require"
  if aws secretsmanager describe-secret --secret-id "$SECRET_NAME" >/dev/null 2>&1; then
    aws secretsmanager put-secret-value --secret-id "$SECRET_NAME" --secret-string "$url" >/dev/null
  else
    aws secretsmanager create-secret --name "$SECRET_NAME" --secret-string "$url" \
      --description "Exam database connection string (DATABASE_URL)" --tags "Key=Project,Value=$PREFIX" >/dev/null
  fi
  aws rds create-db-instance \
    --db-instance-identifier "$DB_ID" \
    --engine postgres \
    --db-instance-class "$DB_CLASS" \
    --allocated-storage 20 --storage-type gp3 \
    --master-username exam --master-user-password "$DB_PASSWORD" \
    --db-name exam \
    --db-subnet-group-name "$PREFIX-db-subnets" \
    --vpc-security-group-ids "$DB_SG" \
    --no-publicly-accessible \
    --storage-encrypted \
    --backup-retention-period 1 \
    --no-multi-az \
    --no-deletion-protection \
    --enable-cloudwatch-logs-exports postgresql \
    --tags "Key=Project,Value=$PREFIX" "Key=Role,Value=db" >/dev/null
  unset DB_PASSWORD url
  ok "creating..."
fi
ok "waiting until it is available (5-10 minutes; if CloudShell disconnects, run this script again)"
aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
save DB_HOST "$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --query 'DBInstances[0].Endpoint.Address' --output text)"
url=$(aws secretsmanager get-secret-value --secret-id "$SECRET_NAME" --query SecretString --output text)
if [[ $url == *@PENDING:* ]]; then
  aws secretsmanager put-secret-value --secret-id "$SECRET_NAME" --secret-string "${url/@PENDING:/@$DB_HOST:}" >/dev/null
fi
unset url
save SECRET_ARN "$(aws secretsmanager describe-secret --secret-id "$SECRET_NAME" --query ARN --output text)"
ok "endpoint $DB_HOST (private), connection string in Secrets Manager: $SECRET_NAME"

if [[ "$ENABLE_CACHE" == yes ]]; then
  say "ElastiCache Redis $PREFIX-cache"
  if ! aws elasticache describe-cache-subnet-groups --cache-subnet-group-name "$PREFIX-cache-subnets" >/dev/null 2>&1; then
    aws elasticache create-cache-subnet-group --cache-subnet-group-name "$PREFIX-cache-subnets" \
      --cache-subnet-group-description "Private subnets for the exam cache" \
      --subnet-ids "$PRIVATE_SUBNET_1" "$PRIVATE_SUBNET_2" >/dev/null
  fi
  if ! aws elasticache describe-cache-clusters --cache-cluster-id "$PREFIX-cache" >/dev/null 2>&1; then
    aws elasticache create-cache-cluster --cache-cluster-id "$PREFIX-cache" \
      --engine redis --cache-node-type cache.t3.micro --num-cache-nodes 1 \
      --cache-subnet-group-name "$PREFIX-cache-subnets" --security-group-ids "$CACHE_SG" \
      --tags "Key=Project,Value=$PREFIX" >/dev/null
    ok "creating..."
  fi
  ok "waiting until it is available (about 10 minutes; if CloudShell disconnects, run this script again)"
  aws elasticache wait cache-cluster-available --cache-cluster-id "$PREFIX-cache"
  save CACHE_HOST "$(aws elasticache describe-cache-clusters --cache-cluster-id "$PREFIX-cache" \
    --show-cache-node-info --query 'CacheClusters[0].CacheNodes[0].Endpoint.Address' --output text)"
  ok "Redis at $CACHE_HOST:6379 (private)"
fi

echo
echo "Screenshot: RDS -> Databases -> $DB_ID -> Connectivity & security (Publicly accessible: No, private subnets, db-sg)"
