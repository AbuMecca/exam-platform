#!/usr/bin/env bash
# shellcheck disable=SC2034  # the names below are used by the scripts that source this file
# Shared settings and helpers for the aws/*.sh scripts. Sourced by each script, never run alone.
# Run the scripts in AWS CloudShell, from the repository folder: ./aws/02-network.sh
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
# config.env may hold only NAME=value lines and comments. A command pasted into it (for example
# ./aws/01-iam.sh) would run every time a script loads it, and loop until the shell runs out of processes.
if bad=$(grep -nvE '^[[:space:]]*(#.*)?$|^[A-Z_]+=' "$HERE/config.env"); then
  printf '\033[31mERROR\033[0m aws/config.env must contain only NAME=value lines; remove these lines:\n%s\n' "$bad" >&2
  printf 'Or start again from the original: git checkout aws/config.env\n' >&2
  exit 1
fi
# shellcheck source=aws/config.env
source "$HERE/config.env"

# IDs created by earlier scripts are remembered here (git-ignored).
STATE="$HERE/state.env"
touch "$STATE"
# shellcheck disable=SC1090
source "$STATE"

export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""
ACCOUNT=${ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}

# Fixed names, so cleanup works even if state.env is lost.
CLUSTER="$PREFIX-cluster"
SERVICE="$PREFIX-app"
FAMILY="$PREFIX-app"
DB_ID="$PREFIX-db"
SECRET_NAME="$PREFIX/db"
LOG_GROUP="/ecs/$PREFIX"
EXEC_ROLE="$PREFIX-task-execution-role"
DEPLOY_ROLE="$PREFIX-github-deploy"
KEY_NAME="$PREFIX-jump-key"
KEY_FILE="$HOME/$PREFIX-jump-key.pem"
ALARM_TOPIC="$PREFIX-alerts"

say()  { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
ok()   { printf '\033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '\033[33mWARN\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31mERROR\033[0m %s\n' "$*" >&2; exit 1; }

# save NAME VALUE: remember an ID for the next scripts.
save() {
  local name=$1 value=$2
  sed -i "/^$name=/d" "$STATE"
  echo "$name=$value" >> "$STATE"
  printf -v "$name" '%s' "$value"
}

# need NAME...: stop with a clear message if an earlier script has not run.
need() {
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || die "$name is not set: run the earlier aws/ scripts first (see RUNBOOK.md)"
  done
}

# render FILE: print a policy template with the account, region and prefix filled in.
render() {
  sed -e "s/__ACCOUNT__/$ACCOUNT/g" -e "s/__REGION__/$REGION/g" -e "s/__PREFIX__/$PREFIX/g" "$1"
}

# tagspec TYPE NAME [ROLE]: EC2 --tag-specifications value.
tagspec() {
  local tags="{Key=Name,Value=$2},{Key=Project,Value=$PREFIX}"
  [[ -n "${3:-}" ]] && tags+=",{Key=Role,Value=$3}"
  echo "ResourceType=$1,Tags=[$tags]"
}

# put_policy NAME FILE: create a customer-managed policy, or replace its content.
# Prints the policy ARN.
put_policy() {
  local name=$1 file=$2 arn doc
  arn="arn:aws:iam::$ACCOUNT:policy/$name"
  doc=$(render "$file")
  if aws iam get-policy --policy-arn "$arn" >/dev/null 2>&1; then
    # IAM keeps at most 5 versions: drop the old ones, then add the new default.
    for version in $(aws iam list-policy-versions --policy-arn "$arn" \
        --query 'Versions[?!IsDefaultVersion].VersionId' --output text); do
      aws iam delete-policy-version --policy-arn "$arn" --version-id "$version"
    done
    aws iam create-policy-version --policy-arn "$arn" --policy-document "$doc" --set-as-default >/dev/null
  else
    aws iam create-policy --policy-name "$name" --policy-document "$doc" \
      --tags "Key=Project,Value=$PREFIX" >/dev/null
  fi
  echo "$arn"
}
