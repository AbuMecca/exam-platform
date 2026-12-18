#!/usr/bin/env bash
# Word doc Step 2a: the network.
#
#   VPC 10.20.0.0/16 in 2 Availability Zones
#   public  subnets 10.20.1.0/24, 10.20.2.0/24   load balancer, app tasks, jump server (route to the internet)
#   private subnets 10.20.11.0/24, 10.20.12.0/24 database and cache (no route to the internet at all)
#
#   Security groups, each layer only trusts the one in front of it:
#     alb-sg   80/443 from anywhere (Cloudflare in front of it, see 09-origin-lock.sh)
#     app-sg   80 from alb-sg and jump-sg
#     jump-sg  22 from this CloudShell's IP (and EXTRA_SSH_CIDR) only
#     db-sg    5432 from app-sg and jump-sg
#     cache-sg 6379 from app-sg and jump-sg
source "$(dirname "$0")/common.sh"

say "VPC"
if [[ -z "${VPC_ID:-}" ]]; then
  save VPC_ID "$(aws ec2 create-vpc --cidr-block 10.20.0.0/16 \
    --tag-specifications "$(tagspec vpc "$PREFIX-vpc")" --query Vpc.VpcId --output text)"
  aws ec2 wait vpc-available --vpc-ids "$VPC_ID"
  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames '{"Value":true}'
fi
ok "VPC $VPC_ID"

read -r AZ1 AZ2 < <(aws ec2 describe-availability-zones \
  --filters Name=state,Values=available Name=zone-type,Values=availability-zone \
  --query 'AvailabilityZones[0:2].ZoneName' --output text)

# subnet VAR CIDR AZ NAME
subnet() {
  if [[ -z "${!1:-}" ]]; then
    save "$1" "$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$2" --availability-zone "$3" \
      --tag-specifications "$(tagspec subnet "$4")" --query Subnet.SubnetId --output text)"
  fi
  ok "subnet $4 ${!1} ($2, $3)"
}

say "Subnets"
subnet PUBLIC_SUBNET_1  10.20.1.0/24  "$AZ1" "$PREFIX-public-1"
subnet PUBLIC_SUBNET_2  10.20.2.0/24  "$AZ2" "$PREFIX-public-2"
subnet PRIVATE_SUBNET_1 10.20.11.0/24 "$AZ1" "$PREFIX-private-1"
subnet PRIVATE_SUBNET_2 10.20.12.0/24 "$AZ2" "$PREFIX-private-2"
for s in "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2"; do
  aws ec2 modify-subnet-attribute --subnet-id "$s" --map-public-ip-on-launch
done

say "Internet gateway and route tables"
if [[ -z "${IGW_ID:-}" ]]; then
  save IGW_ID "$(aws ec2 create-internet-gateway \
    --tag-specifications "$(tagspec internet-gateway "$PREFIX-igw")" --query InternetGateway.InternetGatewayId --output text)"
  aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
fi
ok "internet gateway $IGW_ID"

if [[ -z "${PUBLIC_RT:-}" ]]; then
  save PUBLIC_RT "$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
    --tag-specifications "$(tagspec route-table "$PREFIX-public-rt")" --query RouteTable.RouteTableId --output text)"
  aws ec2 create-route --route-table-id "$PUBLIC_RT" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" >/dev/null
  aws ec2 associate-route-table --route-table-id "$PUBLIC_RT" --subnet-id "$PUBLIC_SUBNET_1" >/dev/null
  aws ec2 associate-route-table --route-table-id "$PUBLIC_RT" --subnet-id "$PUBLIC_SUBNET_2" >/dev/null
fi
ok "public route table $PUBLIC_RT: 0.0.0.0/0 -> $IGW_ID"

if [[ -z "${PRIVATE_RT:-}" ]]; then
  save PRIVATE_RT "$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
    --tag-specifications "$(tagspec route-table "$PREFIX-private-rt")" --query RouteTable.RouteTableId --output text)"
  aws ec2 associate-route-table --route-table-id "$PRIVATE_RT" --subnet-id "$PRIVATE_SUBNET_1" >/dev/null
  aws ec2 associate-route-table --route-table-id "$PRIVATE_RT" --subnet-id "$PRIVATE_SUBNET_2" >/dev/null
fi
ok "private route table $PRIVATE_RT: local only, no internet route"

# sg VAR NAME DESCRIPTION
sg() {
  if [[ -z "${!1:-}" ]]; then
    save "$1" "$(aws ec2 create-security-group --vpc-id "$VPC_ID" --group-name "$2" --description "$3" \
      --tag-specifications "$(tagspec security-group "$2")" --query GroupId --output text)"
  fi
  ok "security group $2 ${!1}"
}

# allow SG PORT SOURCE   (SOURCE is a CIDR or a security group ID). Ignores "already exists".
allow() {
  local from=(--cidr "$3")
  [[ "$3" == sg-* ]] && from=(--source-group "$3")
  aws ec2 authorize-security-group-ingress --group-id "$1" --protocol tcp --port "$2" "${from[@]}" >/dev/null 2>&1 || true
}

say "Security groups"
sg ALB_SG   "$PREFIX-alb-sg"   "Load balancer: HTTP/HTTPS from the internet (Cloudflare)"
sg APP_SG   "$PREFIX-app-sg"   "Exam app tasks: only from the load balancer and the jump server"
sg JUMP_SG  "$PREFIX-jump-sg"  "Jump server: SSH from admin IPs only"
sg DB_SG    "$PREFIX-db-sg"    "PostgreSQL: only from the app and the jump server"
sg CACHE_SG "$PREFIX-cache-sg" "Redis: only from the app and the jump server"

MY_IP=$(curl -s https://checkip.amazonaws.com)
allow "$ALB_SG"   80   0.0.0.0/0
allow "$ALB_SG"   443  0.0.0.0/0
allow "$APP_SG"   80   "$ALB_SG"
allow "$APP_SG"   80   "$JUMP_SG"
allow "$JUMP_SG"  22   "$MY_IP/32"
[[ -n "$EXTRA_SSH_CIDR" ]] && allow "$JUMP_SG" 22 "$EXTRA_SSH_CIDR"
allow "$DB_SG"    5432 "$APP_SG"
allow "$DB_SG"    5432 "$JUMP_SG"
allow "$CACHE_SG" 6379 "$APP_SG"
allow "$CACHE_SG" 6379 "$JUMP_SG"
ok "rules added (SSH allowed from $MY_IP${EXTRA_SSH_CIDR:+ and $EXTRA_SSH_CIDR})"

echo
echo "Screenshot: VPC console -> Your VPCs -> $PREFIX-vpc -> Resource map, and Security Groups -> $PREFIX-db-sg -> Inbound rules"
