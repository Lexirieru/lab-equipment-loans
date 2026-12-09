#!/usr/bin/env bash
# Shared names and helpers for deploy.sh, cleanup.sh, status.sh and the tests.
# Every resource is named with the "loans" prefix so cleanup finds all of it.

export AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

PROJECT="lab-equipment-loans"
CLUSTER="loans-cluster"
ALB_NAME="loans-alb"
TG_CATALOG="loans-catalog-tg"
TG_ADMIN="loans-admin-tg"
SG_ALB="loans-alb-sg"
SG_ECS="loans-ecs-sg"
SG_DB="loans-db-sg"
DB_ID="loans-db"
DB_SUBNET_GROUP="loans-db-subnets"
DB_NAME="equipment_loans"
DB_USER="loansadmin"
LOG_GROUP="/ecs/lab-equipment-loans"
SSM_PARAM="/lab-equipment-loans/db-password"
SERVICES="admin-service catalog-service"

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$INFRA_DIR/.." && pwd)"
STATE_FILE="$INFRA_DIR/.state"   # ignored by git; holds the generated DB password

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

state_get() { [ -f "$STATE_FILE" ] && grep -E "^$1=" "$STATE_FILE" | tail -1 | cut -d= -f2- || true; }
state_set() {
  touch "$STATE_FILE"; chmod 600 "$STATE_FILE"
  grep -vE "^$1=" "$STATE_FILE" > "$STATE_FILE.tmp" || true
  echo "$1=$2" >> "$STATE_FILE.tmp"; mv "$STATE_FILE.tmp" "$STATE_FILE"
}

account_id() { aws sts get-caller-identity --query Account --output text; }

vpc_id() {
  local id
  id=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=LabVPC --query 'Vpcs[0].VpcId' --output text)
  if [ "$id" = "None" ] || [ -z "$id" ]; then
    id=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
  fi
  [ "$id" != "None" ] && [ -n "$id" ] || die "No LabVPC or default VPC found"
  echo "$id"
}

# Prints subnet IDs whose Name tag matches the pattern (e.g. "*Public*"),
# one per Availability Zone.
subnets_like() {
  aws ec2 describe-subnets --filters Name=vpc-id,Values="$1" "Name=tag:Name,Values=$2" \
    --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text | sort -u -k1,1 | awk '{print $2}'
}

sg_id() {
  aws ec2 describe-security-groups --filters Name=vpc-id,Values="$1" Name=group-name,Values="$2" \
    --query 'SecurityGroups[0].GroupId' --output text
}

alb_arn() {
  aws elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || echo None
}

alb_dns() {
  aws elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null || echo None
}

tg_arn() {
  aws elbv2 describe-target-groups --names "$1" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || echo None
}

running_tasks() {
  aws ecs list-tasks --cluster "$CLUSTER" --service-name "$1" --desired-status RUNNING \
    --query 'taskArns[]' --output text 2>/dev/null | tr '\t' '\n' | awk -F/ 'NF{print $NF}'
}

base_url() {
  local dns; dns=$(alb_dns)
  [ "$dns" != "None" ] && [ -n "$dns" ] || die "Load balancer $ALB_NAME not found. Run infra/deploy.sh first."
  echo "http://$dns"
}

# The RDS instance in use: our own loans-db, or the lab's instance deploy.sh reused.
db_instance() { local d; d=$(state_get DB_INSTANCE); echo "${d:-$DB_ID}"; }
