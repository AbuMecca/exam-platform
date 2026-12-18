#!/usr/bin/env bash
# Word doc Step 2c: the jump server (bastion), the only door to the database and the internal servers.
#
#   Small Amazon Linux 2023 instance in a public subnet, tagged Role=jump.
#   SSH only from the admin IPs in jump-sg, key-based login, IMDSv2 required.
#   It has the psql and redis clients, so the DBA works from here.
source "$(dirname "$0")/common.sh"
need PUBLIC_SUBNET_1 JUMP_SG

say "SSH key pair $KEY_NAME"
if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  umask 077
  aws ec2 create-key-pair --key-name "$KEY_NAME" --key-type ed25519 \
    --tag-specifications "$(tagspec key-pair "$KEY_NAME")" --query KeyMaterial --output text > "$KEY_FILE"
  chmod 400 "$KEY_FILE"
fi
[[ -f "$KEY_FILE" ]] || die "key pair $KEY_NAME exists but $KEY_FILE is missing: delete the key pair in EC2 -> Key pairs and run this again"
ok "private key in $KEY_FILE (never commit or screenshot it)"

say "Jump server"
if [[ -z "${JUMP_ID:-}" ]]; then
  AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query Parameter.Value --output text)
  USER_DATA=$(cat <<'EOF'
#!/bin/bash
dnf install -y postgresql17 || dnf install -y postgresql16 || dnf install -y postgresql15
dnf install -y redis6 || true
EOF
)
  save JUMP_ID "$(aws ec2 run-instances --image-id "$AMI" --instance-type t3.micro \
    --subnet-id "$PUBLIC_SUBNET_1" --security-group-ids "$JUMP_SG" --key-name "$KEY_NAME" \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=8,VolumeType=gp3,Encrypted=true}' \
    --user-data "$USER_DATA" \
    --tag-specifications "$(tagspec instance "$PREFIX-jump" jump)" "$(tagspec volume "$PREFIX-jump" jump)" \
    --query 'Instances[0].InstanceId' --output text)"
  ok "launched $JUMP_ID, waiting until it is running..."
  aws ec2 wait instance-running --instance-ids "$JUMP_ID"
fi
save JUMP_IP "$(aws ec2 describe-instances --instance-ids "$JUMP_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
ok "jump server $JUMP_ID at $JUMP_IP"

cat <<EOF

Connect (give it a minute to finish installing psql):
  ssh -i $KEY_FILE ec2-user@$JUMP_IP
Run SQL on the private database through it:
  ./tools/db-via-jump.sh "SELECT now();"
EOF
