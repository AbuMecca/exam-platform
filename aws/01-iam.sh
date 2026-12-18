#!/usr/bin/env bash
# Word doc Step 1: role-based, least-privilege IAM + a budget alert.
#
# One IAM group per team role, each with its own scoped policy (aws/iam/*.json),
# and one user per role. Users get console sign-in only: no access keys anywhere.
source "$(dirname "$0")/common.sh"

[[ "$ALERT_EMAIL" != "you@example.com" ]] || die "set ALERT_EMAIL in aws/config.env first"

ROLES=(frontend backend dba ops)
declare -A USERS=(
  [frontend]="$PREFIX-frontend-dev"
  [backend]="$PREFIX-backend-dev"
  [dba]="$PREFIX-dba"
  [ops]="$PREFIX-ops-admin"
)
PASSWORDS="$HOME/$PREFIX-console-passwords.txt"

say "Policies and groups: one per team role"
for role in "${ROLES[@]}"; do
  group="$PREFIX-$role"
  arn=$(put_policy "$PREFIX-$role-policy" "$HERE/iam/$role-policy.json")
  aws iam get-group --group-name "$group" >/dev/null 2>&1 || aws iam create-group --group-name "$group" >/dev/null
  aws iam attach-group-policy --group-name "$group" --policy-arn "$arn"
  aws iam attach-group-policy --group-name "$group" --policy-arn arn:aws:iam::aws:policy/IAMUserChangePassword
  ok "group $group  <-  $PREFIX-$role-policy"
done

say "Users: one per role, console sign-in only (no access keys)"
umask 077
for role in "${ROLES[@]}"; do
  user=${USERS[$role]}
  if ! aws iam get-user --user-name "$user" >/dev/null 2>&1; then
    aws iam create-user --user-name "$user" --tags "Key=Project,Value=$PREFIX" "Key=Role,Value=$role" >/dev/null
  fi
  aws iam add-user-to-group --user-name "$user" --group-name "$PREFIX-$role"
  if ! aws iam get-login-profile --user-name "$user" >/dev/null 2>&1; then
    password="Ex-$(openssl rand -base64 18 | tr -d '/+=')-9a"
    aws iam create-login-profile --user-name "$user" --password "$password" --no-password-reset-required >/dev/null
    echo "$user  $password" >> "$PASSWORDS"
  fi
  ok "user $user  in  $PREFIX-$role"
done

say "Budget alert ($BUDGET_USD USD per month -> $ALERT_EMAIL)"
if aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$PREFIX-budget" >/dev/null 2>&1; then
  ok "budget $PREFIX-budget already exists"
else
  notify() { # notify TYPE PERCENT
    echo "{\"Notification\":{\"NotificationType\":\"$1\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":$2,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":[{\"SubscriptionType\":\"EMAIL\",\"Address\":\"$ALERT_EMAIL\"}]}"
  }
  if aws budgets create-budget --account-id "$ACCOUNT" \
      --budget "{\"BudgetName\":\"$PREFIX-budget\",\"BudgetLimit\":{\"Amount\":\"$BUDGET_USD\",\"Unit\":\"USD\"},\"TimeUnit\":\"MONTHLY\",\"BudgetType\":\"COST\"}" \
      --notifications-with-subscribers "[$(notify ACTUAL 50),$(notify ACTUAL 80),$(notify FORECASTED 100)]"; then
    ok "budget $PREFIX-budget with alerts at 50% and 80% actual, 100% forecast"
  else
    warn "could not create the budget from the CLI. Create it in the console: Billing -> Budgets -> Create budget -> Monthly cost budget, $BUDGET_USD USD, email $ALERT_EMAIL"
  fi
fi

cat <<EOF

Done. Next:
  ./aws/01b-iam-test.sh                         prove allowed vs denied for every role (screenshot)
  Console sign-in page: https://$ACCOUNT.signin.aws.amazon.com/console
  Passwords are in $PASSWORDS (read it with cat; keep it out of screenshots)
EOF
