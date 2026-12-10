#!/usr/bin/env bash
# Deploys the whole stack to AWS:
#   ECR images -> RDS MySQL -> ECS Fargate (2 tasks per service, 2 AZs)
#   -> Application Load Balancer (path routing, /admin limited by source IP)
#   -> CloudWatch Logs.
#
# Usage (from the repo root, in Cloud9 or any shell with AWS credentials):
#   ADMIN_CIDRS="203.0.113.7/32" ./infra/deploy.sh
#
# Optional environment variables:
#   ADMIN_CIDRS          Comma-separated CIDRs allowed to reach /admin.
#                        Default: this machine's public IP. Add your laptop IP
#                        so you can open /admin in your browser.
#   DESIRED_COUNT        Tasks per service (default 2).
#   ECS_EXECUTION_ROLE   Role name for ECS to pull images and write logs.
#                        Default: first of PipelineRole, LabRole,
#                        ecsTaskExecutionRole that exists.
#   DB_INSTANCE_ID       Use this existing RDS MySQL instance (for example the
#                        lab's supplierdb) instead of creating loans-db.
#                        Needs APP_DB_USER and APP_DB_PASSWORD.
#   USE_EXISTING_DB=1    Skip trying to create loans-db; use the one MySQL
#                        instance already in the VPC.
#                        Default: try to create a dedicated db.t3.micro
#                        (loans-db); if not allowed, use the existing one.
#   APP_DB_USER          Master user of that instance (default admin).
#   APP_DB_PASSWORD      Its password. For a new instance it is generated once
#                        and kept in infra/.state (git-ignored, chmod 600).
#                        Never commit it.
#
# Safe to run again: existing resources are reused, task definitions get a new
# revision and the services roll to it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

DESIRED_COUNT="${DESIRED_COUNT:-2}"
command -v aws >/dev/null || die "AWS CLI not found"
command -v docker >/dev/null || die "Docker not found"

log "Account and network"
ACCOUNT_ID=$(account_id)
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
VPC_ID=$(vpc_id)
PUBLIC_SUBNETS=$(subnets_like "$VPC_ID" "*ublic*")
if [ "$(echo "$PUBLIC_SUBNETS" | grep -c .)" -lt 2 ]; then
  PUBLIC_SUBNETS=$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=map-public-ip-on-launch,Values=true \
    --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text | sort -u -k1,1 | awk '{print $2}')
fi
[ "$(echo "$PUBLIC_SUBNETS" | grep -c .)" -ge 2 ] || die "Need public subnets in 2 Availability Zones in $VPC_ID"
PUBLIC_SUBNETS=$(echo "$PUBLIC_SUBNETS" | head -2)
PRIVATE_SUBNETS=$(subnets_like "$VPC_ID" "*rivate*" | head -2)
[ "$(echo "$PRIVATE_SUBNETS" | grep -c .)" -ge 2 ] || PRIVATE_SUBNETS="$PUBLIC_SUBNETS"
SUBNET_CSV=$(echo "$PUBLIC_SUBNETS" | paste -sd, -)
info "Account  $ACCOUNT_ID ($AWS_REGION)"
info "VPC      $VPC_ID"
info "Public   $(echo $PUBLIC_SUBNETS)  (ALB + ECS tasks)"
info "Private  $(echo $PRIVATE_SUBNETS)  (RDS)"

EXEC_ROLE_NAME="${ECS_EXECUTION_ROLE:-}"
if [ -z "$EXEC_ROLE_NAME" ]; then
  for r in PipelineRole LabRole ecsTaskExecutionRole; do
    if aws iam get-role --role-name "$r" >/dev/null 2>&1; then EXEC_ROLE_NAME="$r"; break; fi
  done
  # The lab may not allow iam:GetRole; its instructions use PipelineRole.
  EXEC_ROLE_NAME="${EXEC_ROLE_NAME:-PipelineRole}"
fi
[ -n "$EXEC_ROLE_NAME" ] || die "No execution role found. Set ECS_EXECUTION_ROLE."
EXEC_ROLE_ARN="arn:aws:iam::$ACCOUNT_ID:role/$EXEC_ROLE_NAME"
info "ECS role $EXEC_ROLE_ARN"

if [ -z "${ADMIN_CIDRS:-}" ]; then
  ADMIN_CIDRS="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')/32"
  warn "ADMIN_CIDRS not set; only this machine ($ADMIN_CIDRS) can reach /admin."
fi
SELF_CIDR="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')/32"
case ",$ADMIN_CIDRS," in *",$SELF_CIDR,"*) ;; *) ADMIN_CIDRS="$ADMIN_CIDRS,$SELF_CIDR" ;; esac
state_set ADMIN_CIDRS "$ADMIN_CIDRS"
state_set SELF_CIDR "$SELF_CIDR"
info "/admin   allowed from $ADMIN_CIDRS"

# ---------------------------------------------------------------- images
log "Build and push images to ECR"
VERSION=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M)
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
for svc in $SERVICES; do
  aws ecr describe-repositories --repository-names "$svc" >/dev/null 2>&1 \
    || aws ecr create-repository --repository-name "$svc" >/dev/null
  docker build -q -t "$svc:$VERSION" "$REPO_DIR/$svc" >/dev/null
  for tag in "$VERSION" latest; do
    docker tag "$svc:$VERSION" "$REGISTRY/$svc:$tag"
    docker push -q "$REGISTRY/$svc:$tag" >/dev/null
  done
  info "$svc -> $REGISTRY/$svc:$VERSION"
done

# ---------------------------------------------------------------- security groups
log "Security groups (ALB -> ECS, RDS rule added below)"
ensure_sg() {
  local name=$1 desc=$2 id
  id=$(sg_id "$VPC_ID" "$name")
  if [ "$id" = "None" ] || [ -z "$id" ]; then
    id=$(aws ec2 create-security-group --group-name "$name" --description "$desc" --vpc-id "$VPC_ID" \
      --query GroupId --output text)
  fi
  echo "$id"
}
allow() { # sg port source(cidr|sg-id)
  if [[ $3 == sg-* ]]; then
    aws ec2 authorize-security-group-ingress --group-id "$1" --protocol tcp --port "$2" --source-group "$3" >/dev/null 2>&1 || true
  else
    aws ec2 authorize-security-group-ingress --group-id "$1" --protocol tcp --port "$2" --cidr "$3" >/dev/null 2>&1 || true
  fi
}
ALB_SG=$(ensure_sg "$SG_ALB" "Load balancer: HTTP from the internet")
ECS_SG=$(ensure_sg "$SG_ECS" "ECS tasks: port 8080 from the load balancer only")
allow "$ALB_SG" 80 0.0.0.0/0
allow "$ECS_SG" 8080 "$ALB_SG"
info "$SG_ALB $ALB_SG : 80 from 0.0.0.0/0"
info "$SG_ECS $ECS_SG : 8080 from $SG_ALB"

# ---------------------------------------------------------------- database
# Preferred: a dedicated instance whose security group only admits the ECS
# tasks. If the account does not allow creating one, fall back to the MySQL
# instance that already exists in the VPC (the lab's supplierdb).
DB_ID_USE="${DB_INSTANCE_ID:-}"
try_create_db() {
  aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1 && return 0
  local sg; sg=$(ensure_sg "$SG_DB" "RDS: MySQL from ECS tasks only")
  allow "$sg" 3306 "$ECS_SG"
  local pw="${APP_DB_PASSWORD:-$(state_get DB_PASSWORD)}"; [ -n "$pw" ] || pw=$(openssl rand -hex 16)
  state_set DB_PASSWORD "$pw"
  aws rds describe-db-subnet-groups --db-subnet-group-name "$DB_SUBNET_GROUP" >/dev/null 2>&1 \
    || aws rds create-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP" \
         --db-subnet-group-description "Subnets for $DB_ID" --subnet-ids $PRIVATE_SUBNETS >/dev/null 2>&1 \
    || return 1
  aws rds create-db-instance --db-instance-identifier "$DB_ID" \
    --engine mysql --db-instance-class db.t3.micro --allocated-storage 20 --storage-type gp2 \
    --db-name "$DB_NAME" --master-username "$DB_USER" --master-user-password "$pw" \
    --vpc-security-group-ids "$sg" --db-subnet-group-name "$DB_SUBNET_GROUP" \
    --no-publicly-accessible --storage-encrypted --backup-retention-period 1 --no-multi-az >/dev/null 2>&1 \
    || return 1
  info "Creating database instance $DB_ID (about 5 to 10 minutes)..."
}
if [ -z "$DB_ID_USE" ] && [ "${USE_EXISTING_DB:-0}" != 1 ]; then
  if try_create_db; then
    DB_ID_USE="$DB_ID"
  else
    warn "Creating a dedicated RDS instance is not allowed here; falling back to the existing one."
    aws ec2 delete-security-group --group-id "$(sg_id "$VPC_ID" "$SG_DB")" >/dev/null 2>&1 || true
    state_set DB_PASSWORD ""
  fi
fi
if [ -z "$DB_ID_USE" ]; then
  EXISTING=$(aws rds describe-db-instances --query "DBInstances[?Engine=='mysql' && DBSubnetGroup.VpcId=='$VPC_ID' && DBInstanceIdentifier!='$DB_ID'].DBInstanceIdentifier" --output text)
  [ "$(echo $EXISTING | wc -w)" = 1 ] || die "Found '$EXISTING'. Set DB_INSTANCE_ID to the instance to use."
  DB_ID_USE="$EXISTING"
fi

if [ -n "$DB_ID_USE" ] && [ "$DB_ID_USE" != "$DB_ID" ]; then
  log "RDS MySQL: reusing existing instance $DB_ID_USE"
  DB_USER="${APP_DB_USER:-admin}"
  DB_PASSWORD="${APP_DB_PASSWORD:-}"
  if [ -z "$DB_PASSWORD" ] && [ -z "$(state_get ADMIN_APP_PASSWORD)" ]; then
    die "Set APP_DB_PASSWORD to the master password of $DB_ID_USE (used once to create app users; never stored)."
  fi
  # Reuse its own security group, and let only the ECS tasks in on 3306.
  DB_SG=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID_USE" --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId' --output text)
  allow "$DB_SG" 3306 "$ECS_SG"
  state_set DB_SHARED 1
  info "$DB_SG : added 3306 from $SG_ECS"
else
  log "RDS MySQL: dedicated instance $DB_ID"
  DB_PASSWORD="$(state_get DB_PASSWORD)"
  [ -n "$DB_PASSWORD" ] || die "Password for $DB_ID not found in infra/.state; set APP_DB_PASSWORD."
  DB_SG=$(sg_id "$VPC_ID" "$SG_DB")
  info "$SG_DB $DB_SG : 3306 from $SG_ECS only"
  state_set DB_SHARED 0
fi
[ "$(state_get DB_SHARED)" = 1 ] || state_set DB_PASSWORD "$DB_PASSWORD"
state_set DB_INSTANCE "$DB_ID_USE"
state_set DB_SG "$DB_SG"
aws rds wait db-instance-available --db-instance-identifier "$DB_ID_USE"
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID_USE" --query 'DBInstances[0].Endpoint.Address' --output text)
info "Endpoint $DB_HOST, database $DB_NAME"

# Least privilege: admin-service gets read/write on equipment_loans only,
# catalog-service gets SELECT only. The master login is used just for this.
ADMIN_APP_USER=loans_admin; READER_APP_USER=loans_reader
ADMIN_APP_PASSWORD=$(state_get ADMIN_APP_PASSWORD); READER_APP_PASSWORD=$(state_get READER_APP_PASSWORD)
if [ -n "$DB_PASSWORD" ] && command -v mysql >/dev/null \
   && MYSQL_PWD="$DB_PASSWORD" mysql -h "$DB_HOST" -u "$DB_USER" --connect-timeout=5 -e 'SELECT 1' >/dev/null 2>&1; then
  [ -n "$ADMIN_APP_PASSWORD" ] || ADMIN_APP_PASSWORD=$(openssl rand -hex 16)
  [ -n "$READER_APP_PASSWORD" ] || READER_APP_PASSWORD=$(openssl rand -hex 16)
  MYSQL_PWD="$DB_PASSWORD" mysql -h "$DB_HOST" -u "$DB_USER" <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\`;
CREATE USER IF NOT EXISTS '$ADMIN_APP_USER'@'%' IDENTIFIED BY '$ADMIN_APP_PASSWORD';
ALTER USER '$ADMIN_APP_USER'@'%' IDENTIFIED BY '$ADMIN_APP_PASSWORD';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX ON \`$DB_NAME\`.* TO '$ADMIN_APP_USER'@'%';
CREATE USER IF NOT EXISTS '$READER_APP_USER'@'%' IDENTIFIED BY '$READER_APP_PASSWORD';
ALTER USER '$READER_APP_USER'@'%' IDENTIFIED BY '$READER_APP_PASSWORD';
GRANT SELECT ON \`$DB_NAME\`.* TO '$READER_APP_USER'@'%';
SQL
  state_set ADMIN_APP_PASSWORD "$ADMIN_APP_PASSWORD"
  state_set READER_APP_PASSWORD "$READER_APP_PASSWORD"
  info "DB users: $ADMIN_APP_USER (read/write on $DB_NAME), $READER_APP_USER (SELECT only)"
elif [ -n "$ADMIN_APP_PASSWORD" ]; then
  info "DB users: reusing $ADMIN_APP_USER and $READER_APP_USER from infra/.state"
else
  # Database not reachable from here (dedicated instance): fall back to the master login.
  ADMIN_APP_USER="$DB_USER"; READER_APP_USER="$DB_USER"
  ADMIN_APP_PASSWORD="$DB_PASSWORD"; READER_APP_PASSWORD="$DB_PASSWORD"
  warn "Could not reach the database from this machine; both services use the master login."
fi
state_set ADMIN_APP_USER "$ADMIN_APP_USER"; state_set READER_APP_USER "$READER_APP_USER"

# ---------------------------------------------------------------- logs and cluster
log "CloudWatch log group and ECS cluster"
aws logs create-log-group --log-group-name "$LOG_GROUP" 2>/dev/null || true
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7 2>/dev/null || true
# The first ECS call in a fresh account creates the ECS service-linked role,
# and CreateCluster can fail until that role exists, so retry a few times.
for i in 1 2 3 4 5 6; do
  aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[?status==`ACTIVE`].clusterName' --output text | grep -q "$CLUSTER" && break
  aws ecs create-cluster --cluster-name "$CLUSTER" >/dev/null 2>/tmp/ecs-err && break
  [ $i = 6 ] && { cat /tmp/ecs-err; die "Could not create the ECS cluster"; }
  info "ECS service-linked role not ready yet, retrying in 10 s..."; sleep 10
done
info "Cluster $CLUSTER, logs $LOG_GROUP"

# ---------------------------------------------------------------- task definitions
log "Task definitions (version $VERSION)"
register_task() {
  local svc=$1 file user pw
  if [ "$svc" = admin-service ]; then user=$ADMIN_APP_USER; pw=$ADMIN_APP_PASSWORD
  else user=$READER_APP_USER; pw=$READER_APP_PASSWORD; fi
  file=$(mktemp)
  cat > "$file" <<JSON
{
  "family": "loans-$svc",
  "networkMode": "awsvpc",
  "requiresCompatibilities": ["FARGATE"],
  "cpu": "256",
  "memory": "512",
  "executionRoleArn": "$EXEC_ROLE_ARN",
  "runtimePlatform": {"cpuArchitecture": "X86_64", "operatingSystemFamily": "LINUX"},
  "containerDefinitions": [{
    "name": "$svc",
    "image": "$REGISTRY/$svc:$VERSION",
    "essential": true,
    "portMappings": [{"containerPort": 8080, "protocol": "tcp"}],
    "stopTimeout": 15,
    "environment": [
      {"name": "PORT", "value": "8080"},
      {"name": "APP_VERSION", "value": "$VERSION"},
      {"name": "APP_DB_HOST", "value": "$DB_HOST"},
      {"name": "APP_DB_PORT", "value": "3306"},
      {"name": "APP_DB_USER", "value": "$user"},
      {"name": "APP_DB_PASSWORD", "value": "$pw"},
      {"name": "APP_DB_NAME", "value": "$DB_NAME"}
    ],
    "logConfiguration": {
      "logDriver": "awslogs",
      "options": {
        "awslogs-group": "$LOG_GROUP",
        "awslogs-region": "$AWS_REGION",
        "awslogs-stream-prefix": "$svc",
        "awslogs-create-group": "true"
      }
    }
  }]
}
JSON
  aws ecs register-task-definition --cli-input-json "file://$file" --query 'taskDefinition.taskDefinitionArn' --output text
  rm -f "$file"
}
declare -A TASK_DEF
for svc in $SERVICES; do
  TASK_DEF[$svc]=$(register_task "$svc")
  info "${TASK_DEF[$svc]}"
done

# ---------------------------------------------------------------- load balancer
log "Application Load Balancer"
ALB_ARN=$(alb_arn)
if [ "$ALB_ARN" = "None" ]; then
  ALB_ARN=$(aws elbv2 create-load-balancer --name "$ALB_NAME" --type application --scheme internet-facing \
    --subnets $PUBLIC_SUBNETS --security-groups "$ALB_SG" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
fi
ensure_tg() { # name health-path
  local arn; arn=$(tg_arn "$1")
  if [ "$arn" = "None" ]; then
    arn=$(aws elbv2 create-target-group --name "$1" --protocol HTTP --port 8080 --vpc-id "$VPC_ID" \
      --target-type ip --health-check-path "$2" --health-check-interval-seconds 10 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 3 --matcher HttpCode=200 \
      --query 'TargetGroups[0].TargetGroupArn' --output text)
    aws elbv2 modify-target-group-attributes --target-group-arn "$arn" \
      --attributes Key=deregistration_delay.timeout_seconds,Value=15 >/dev/null
  fi
  echo "$arn"
}
TG_CATALOG_ARN=$(ensure_tg "$TG_CATALOG" /health)
TG_ADMIN_ARN=$(ensure_tg "$TG_ADMIN" /admin/health)

LISTENER_ARN=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[?Port==`80`].ListenerArn' --output text)
if [ -z "$LISTENER_ARN" ] || [ "$LISTENER_ARN" = "None" ]; then
  LISTENER_ARN=$(aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTP --port 80 \
    --default-actions Type=forward,TargetGroupArn="$TG_CATALOG_ARN" --query 'Listeners[0].ListenerArn' --output text)
fi

# Rule 10: /admin from an allowed IP -> admin-service. Rule 20: any other /admin -> 403.
CIDR_JSON=$(echo "$ADMIN_CIDRS" | tr ',' '\n' | sed 's/.*/"&"/' | paste -sd, -)
ADMIN_CONDITIONS="[{\"Field\":\"path-pattern\",\"PathPatternConfig\":{\"Values\":[\"/admin\",\"/admin/*\"]}},{\"Field\":\"source-ip\",\"SourceIpConfig\":{\"Values\":[$CIDR_JSON]}}]"
DENY_CONDITIONS='[{"Field":"path-pattern","PathPatternConfig":{"Values":["/admin","/admin/*"]}}]'
DENY_ACTION='[{"Type":"fixed-response","FixedResponseConfig":{"StatusCode":"403","ContentType":"application/json","MessageBody":"{\"error\":\"admin area is restricted to allowed IP addresses\"}"}}]'
rule_arn() {
  aws elbv2 describe-rules --listener-arn "$LISTENER_ARN" --query "Rules[?Priority=='$1'].RuleArn" --output text
}
R10=$(rule_arn 10)
if [ -z "$R10" ]; then
  aws elbv2 create-rule --listener-arn "$LISTENER_ARN" --priority 10 --conditions "$ADMIN_CONDITIONS" \
    --actions Type=forward,TargetGroupArn="$TG_ADMIN_ARN" >/dev/null
else
  aws elbv2 modify-rule --rule-arn "$R10" --conditions "$ADMIN_CONDITIONS" \
    --actions Type=forward,TargetGroupArn="$TG_ADMIN_ARN" >/dev/null
fi
[ -n "$(rule_arn 20)" ] || aws elbv2 create-rule --listener-arn "$LISTENER_ARN" --priority 20 \
  --conditions "$DENY_CONDITIONS" --actions "$DENY_ACTION" >/dev/null
info "Listener :80  /admin* + allowed IP -> $TG_ADMIN | /admin* other IP -> 403 | default -> $TG_CATALOG"

# ---------------------------------------------------------------- services
log "ECS services ($DESIRED_COUNT tasks each, spread over 2 AZs)"
NETCFG="awsvpcConfiguration={subnets=[$SUBNET_CSV],securityGroups=[$ECS_SG],assignPublicIp=ENABLED}"
# admin-service first: it creates the equipment table on startup.
for svc in admin-service catalog-service; do
  if [ "$svc" = admin-service ]; then TG="$TG_ADMIN_ARN"; else TG="$TG_CATALOG_ARN"; fi
  status=$(aws ecs describe-services --cluster "$CLUSTER" --services "$svc" --query 'services[0].status' --output text 2>/dev/null || echo NONE)
  if [ "$status" = "ACTIVE" ]; then
    aws ecs update-service --cluster "$CLUSTER" --service "$svc" --task-definition "${TASK_DEF[$svc]}" \
      --desired-count "$DESIRED_COUNT" >/dev/null
    info "$svc updated"
  else
    aws ecs create-service --cluster "$CLUSTER" --service-name "$svc" --task-definition "${TASK_DEF[$svc]}" \
      --desired-count "$DESIRED_COUNT" --launch-type FARGATE --network-configuration "$NETCFG" \
      --load-balancers "targetGroupArn=$TG,containerName=$svc,containerPort=8080" \
      --health-check-grace-period-seconds 60 \
      --deployment-configuration "minimumHealthyPercent=50,maximumPercent=200,deploymentCircuitBreaker={enable=true,rollback=true}" >/dev/null
    info "$svc created"
  fi
  if [ "$svc" = admin-service ]; then
    info "Waiting for admin-service to become stable..."
    aws ecs wait services-stable --cluster "$CLUSTER" --services admin-service
  fi
done
info "Waiting for catalog-service to become stable..."
aws ecs wait services-stable --cluster "$CLUSTER" --services catalog-service

DNS=$(alb_dns)
state_set ALB_DNS "$DNS"
log "Done"
cat <<EOF
    Catalog page   http://$DNS/
    Catalog API    http://$DNS/api/equipment
    Admin page     http://$DNS/admin        (only from $ADMIN_CIDRS)
    Health         http://$DNS/health   http://$DNS/admin/health
    API docs       http://$DNS/docs   (Swagger UI; Bruno collection in bruno/, set baseUrl to http://$DNS)

    Next: ./infra/status.sh, then the tests in tests/.
    Afterwards: ./infra/cleanup.sh removes everything that costs money.
EOF
