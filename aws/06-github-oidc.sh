#!/usr/bin/env bash
# Word doc Step 3 setup: let GitHub Actions deploy without any stored AWS keys.
#
#   GitHub signs a short-lived OIDC token for each workflow run; AWS trusts it only
#   for your repository ($GITHUB_REPO) and hands back temporary credentials for the
#   role $DEPLOY_ROLE, which may only push the 2 images and update the exam service.
source "$(dirname "$0")/common.sh"
need ALB_DNS
[[ "$GITHUB_REPO" != your-github-user/* ]] || die "set GITHUB_REPO in aws/config.env first"

PROVIDER="arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"

say "GitHub OIDC identity provider"
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER" >/dev/null 2>&1; then
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 \
    --tags "Key=Project,Value=$PREFIX" >/dev/null
fi
ok "$PROVIDER"

say "Deploy role $DEPLOY_ROLE (only $GITHUB_REPO may use it)"
# The token's subject names the repository as repo:OWNER/REPO:... (older format), or with GitHub's
# permanent IDs as repo:OWNER@OWNER_ID/REPO@REPO_ID:... Accept both, pinned to this repository's IDs:
# a repository created later under the same name has other IDs.
owner=${GITHUB_REPO%%/*} repo=${GITHUB_REPO#*/}
ids=$(curl -fsS "https://api.github.com/repos/$GITHUB_REPO" | jq -r '"\(.owner.id) \(.id)"') || ids=""
read -r owner_id repo_id <<< "$ids"
if [[ $owner_id =~ ^[0-9]+$ && $repo_id =~ ^[0-9]+$ ]]; then
  subs="\"repo:$GITHUB_REPO:*\", \"repo:$owner@$owner_id/$repo@$repo_id:*\""
  ok "repository IDs from GitHub: $owner@$owner_id / $repo@$repo_id"
else
  warn "could not read the repository IDs from GitHub: accepting repo:$owner@*/$repo@*:*"
  subs="\"repo:$GITHUB_REPO:*\", \"repo:$owner@*/$repo@*:*\""
fi
trust=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Federated": "$PROVIDER"},
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com"},
      "StringLike": {"token.actions.githubusercontent.com:sub": [$subs]}
    }
  }]
}
EOF
)
if aws iam get-role --role-name "$DEPLOY_ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$DEPLOY_ROLE" --policy-document "$trust"
else
  aws iam create-role --role-name "$DEPLOY_ROLE" --assume-role-policy-document "$trust" \
    --max-session-duration 3600 --tags "Key=Project,Value=$PREFIX" >/dev/null
fi
aws iam put-role-policy --role-name "$DEPLOY_ROLE" --policy-name deploy-exam-service \
  --policy-document "$(render "$HERE/iam/deploy-policy.json")"
ok "arn:aws:iam::$ACCOUNT:role/$DEPLOY_ROLE"

cat <<EOF

Now in GitHub: https://github.com/$GITHUB_REPO/settings/variables/actions
Add these 4 repository VARIABLES (not secrets, none of them is sensitive):

  AWS_REGION            $REGION
  PREFIX                $PREFIX
  AWS_DEPLOY_ROLE_ARN   arn:aws:iam::$ACCOUNT:role/$DEPLOY_ROLE
  SMOKE_URL             http://$ALB_DNS

(After the Cloudflare origin lock, 09-origin-lock.sh tells you what to change.)
Then push a commit to main, or merge a pull request, and watch the Actions tab.
EOF
