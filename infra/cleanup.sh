#!/usr/bin/env bash
# Deletes every paid resource created by deploy.sh, in dependency order:
# ECS services -> cluster -> ALB, listener, target groups -> RDS -> security
# groups -> log group and task definitions. ECR images are kept unless
# DELETE_ECR=1 (storage costs cents; images are evidence).
#
# Usage: ./infra/cleanup.sh          (asks for confirmation)
#        ./infra/cleanup.sh --yes    (no prompt)
set -uo pipefail
source "$(dirname "$0")/lib.sh"

if [ "${1:-}" != "--yes" ]; then
  read -r -p "Delete the ECS services, load balancer, security groups and (if deploy.sh created it) the loans-db database? Type yes: " ok
  [ "$ok" = "yes" ] || die "Cancelled"
fi

VPC_ID=$(vpc_id)

log "ECS services"
for svc in $SERVICES; do
  if aws ecs describe-services --cluster "$CLUSTER" --services "$svc" --query 'services[0].status' --output text 2>/dev/null | grep -q ACTIVE; then
    aws ecs update-service --cluster "$CLUSTER" --service "$svc" --desired-count 0 >/dev/null
    aws ecs delete-service --cluster "$CLUSTER" --service "$svc" --force >/dev/null
    info "deleting $svc"
  fi
done
aws ecs wait services-inactive --cluster "$CLUSTER" --services $SERVICES 2>/dev/null || true

log "ECS cluster"
aws ecs delete-cluster --cluster "$CLUSTER" >/dev/null 2>&1 && info "deleted $CLUSTER" || info "no cluster"

log "Load balancer and target groups"
ALB_ARN=$(alb_arn)
if [ "$ALB_ARN" != "None" ]; then
  aws elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN"
  aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB_ARN" 2>/dev/null || sleep 30
  info "deleted $ALB_NAME"
fi
for tg in "$TG_CATALOG" "$TG_ADMIN"; do
  arn=$(tg_arn "$tg")
  if [ "$arn" != "None" ]; then
    for i in 1 2 3 4 5 6; do aws elbv2 delete-target-group --target-group-arn "$arn" 2>/dev/null && break; sleep 10; done
    info "deleted $tg"
  fi
done

log "RDS database"
DB_INST=$(db_instance)
if [ "$(state_get DB_SHARED)" = 1 ]; then
  # The lab's own database is kept; only the rule deploy.sh added is removed.
  DB_SG=$(state_get DB_SG); ECS_SG=$(sg_id "$VPC_ID" "$SG_ECS")
  [ -n "$DB_SG" ] && [ "$ECS_SG" != "None" ] && aws ec2 revoke-security-group-ingress --group-id "$DB_SG" \
    --protocol tcp --port 3306 --source-group "$ECS_SG" >/dev/null 2>&1
  info "kept shared instance $DB_INST, removed its 3306 rule for $SG_ECS"
  info "(the equipment_loans database inside it stays; stop the instance from the RDS console if the lab allows)"
elif aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1; then
  aws rds delete-db-instance --db-instance-identifier "$DB_ID" --skip-final-snapshot --delete-automated-backups >/dev/null
  info "deleting $DB_ID (takes a few minutes)..."
  aws rds wait db-instance-deleted --db-instance-identifier "$DB_ID"
  info "deleted $DB_ID"
fi
aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP" 2>/dev/null && info "deleted $DB_SUBNET_GROUP"

log "Security groups"
# Remove cross references first, then the groups (ENIs can take a minute to disappear).
for name in "$SG_DB" "$SG_ECS"; do
  id=$(sg_id "$VPC_ID" "$name")
  [ "$id" != "None" ] || continue
  perms=$(aws ec2 describe-security-groups --group-ids "$id" --query 'SecurityGroups[0].IpPermissions' --output json)
  [ "$perms" = "[]" ] || aws ec2 revoke-security-group-ingress --group-id "$id" --ip-permissions "$perms" >/dev/null 2>&1
done
for name in "$SG_DB" "$SG_ECS" "$SG_ALB"; do
  id=$(sg_id "$VPC_ID" "$name")
  [ "$id" != "None" ] || continue
  for i in $(seq 1 12); do aws ec2 delete-security-group --group-id "$id" 2>/dev/null && break; sleep 10; done
  [ "$(sg_id "$VPC_ID" "$name")" = "None" ] && info "deleted $name" || warn "could not delete $name yet; run cleanup again in a minute"
done

log "Logs and task definitions"
aws logs delete-log-group --log-group-name "$LOG_GROUP" 2>/dev/null && info "deleted $LOG_GROUP"
for svc in $SERVICES; do
  for td in $(aws ecs list-task-definitions --family-prefix "loans-$svc" --query 'taskDefinitionArns[]' --output text); do
    aws ecs deregister-task-definition --task-definition "$td" >/dev/null
    aws ecs delete-task-definitions --task-definitions "$td" >/dev/null 2>&1 || true
  done
  info "deregistered loans-$svc task definitions"
done

if [ "${DELETE_ECR:-0}" = "1" ]; then
  log "ECR repositories"
  for svc in $SERVICES; do aws ecr delete-repository --repository-name "$svc" --force >/dev/null 2>&1 && info "deleted $svc"; done
fi

rm -f "$STATE_FILE"
log "Cleanup finished. Remaining check:"
aws ecs list-clusters --query 'clusterArns' --output text
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName' --output text
aws rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,DBInstanceStatus]' --output text
info "(empty lines above mean nothing is left running)"
