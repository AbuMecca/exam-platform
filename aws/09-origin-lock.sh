#!/usr/bin/env bash
# Word doc Step 4 (AWS side): HTTPS at the origin + "origin lock", so nobody can skip Cloudflare's WAF.
#
#   1. The ALB gets an HTTPS listener with the Cloudflare Origin Certificate (Cloudflare SSL mode: Full (strict)).
#   2. The ALB forwards a request only if it carries the secret header X-Origin-Secret,
#      which only Cloudflare adds (a Request Header Transform Rule). Everything else gets 403.
#   3. Plain HTTP on port 80 is removed.
#
# Before running: Cloudflare -> SSL/TLS -> Origin Server -> Create Certificate, then save
# the certificate as ~/origin.pem and the private key as ~/origin.key in CloudShell.
#   ./aws/09-origin-lock.sh exam.your-domain.example
source "$(dirname "$0")/common.sh"
need ALB_ARN ALB_DNS TG_ARN ALB_SG
DOMAIN=${1:?usage: 09-origin-lock.sh HOSTNAME   e.g. exam.batatesbelly.dpdns.org}
[[ -f ~/origin.pem && -f ~/origin.key ]] || die "save the Cloudflare origin certificate as ~/origin.pem and its key as ~/origin.key first"

say "Origin certificate -> ACM"
if [[ -z "${CERT_ARN:-}" ]]; then
  save CERT_ARN "$(aws acm import-certificate --certificate fileb://"$HOME/origin.pem" \
    --private-key fileb://"$HOME/origin.key" --tags "Key=Project,Value=$PREFIX" --query CertificateArn --output text)"
fi
ok "$CERT_ARN"

[[ -n "${ORIGIN_SECRET:-}" ]] || save ORIGIN_SECRET "$(openssl rand -hex 24)"

say "HTTPS listener: secret header -> app, anything else -> 403"
HTTPS_LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`443`].ListenerArn | [0]' --output text)
if [[ "$HTTPS_LISTENER" == None ]]; then
  HTTPS_LISTENER=$(aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTPS --port 443 \
    --certificates "CertificateArn=$CERT_ARN" --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
    --default-actions 'Type=fixed-response,FixedResponseConfig={StatusCode=403,ContentType=text/plain,MessageBody=Forbidden}' \
    --query 'Listeners[0].ListenerArn' --output text)
  aws elbv2 create-rule --listener-arn "$HTTPS_LISTENER" --priority 1 \
    --conditions "Field=http-header,HttpHeaderConfig={HttpHeaderName=X-Origin-Secret,Values=[$ORIGIN_SECRET]}" \
    --actions "Type=forward,TargetGroupArn=$TG_ARN" >/dev/null
fi
ok "HTTPS:443 with TLS 1.2/1.3 only"

HTTP_LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`80`].ListenerArn | [0]' --output text)
if [[ "$HTTP_LISTENER" != None ]]; then
  aws elbv2 delete-listener --listener-arn "$HTTP_LISTENER"
fi
aws ec2 revoke-security-group-ingress --group-id "$ALB_SG" --protocol tcp --port 80 --cidr 0.0.0.0/0 >/dev/null 2>&1 || true
ok "HTTP:80 listener and port-80 rule removed"

say "Check"
sleep 5
echo "Direct to the ALB, no secret:  $(curl -sk -o /dev/null -w '%{http_code}' "https://$ALB_DNS/api/health")   (want 403)"
echo "Direct to the ALB, with secret: $(curl -sk -o /dev/null -w '%{http_code}' -H "X-Origin-Secret: $ORIGIN_SECRET" "https://$ALB_DNS/api/health")   (want 200)"
echo "Through Cloudflare:             $(curl -s -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/health")   (want 200 once the Transform Rule below is saved)"

cat <<EOF

1. Cloudflare -> Rules -> Transform Rules -> Request Header Transform Rule "Add X-Origin-Secret":
     When: (http.host eq "$DOMAIN")
     Then: Set static, header X-Origin-Secret, value: run  grep ORIGIN_SECRET aws/state.env  (blur it in screenshots)
2. Cloudflare -> SSL/TLS -> Overview -> Full (strict)
3. GitHub -> Settings -> Secrets and variables -> Actions:
     Secret   ORIGIN_SECRET   = the same value
     Variable SMOKE_URL       = https://$ALB_DNS
     Variable SMOKE_INSECURE  = 1     (the origin certificate is trusted by Cloudflare, not by curl)
EOF
