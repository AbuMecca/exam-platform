#!/usr/bin/env bash
# Run one line of SQL on the private exam database, through the jump server.
#   ./tools/db-via-jump.sh "SELECT code, title FROM exams;"
# The connection string is read from Secrets Manager (DBA role) and sent over
# SSH on stdin, so it never appears in a command line or a screenshot.
source "$(dirname "$0")/../aws/common.sh"
need JUMP_IP

SQL=${1:-"SELECT now() AS database_time, inet_server_addr() AS database_private_ip, version();"}
DB_URL=$(aws secretsmanager get-secret-value --secret-id "$SECRET_NAME" --query SecretString --output text)

printf '%s\n%s\n' "$DB_URL" "$SQL" | ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new "ec2-user@$JUMP_IP" \
  'read -r url; read -r sql; psql "$url" -c "$sql"'
