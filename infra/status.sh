#!/usr/bin/env bash
# Prints the current state of the deployment: services, tasks per AZ,
# target health, RDS and the URLs. Good for evidence screenshots.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

log "ECS services in $CLUSTER"
aws ecs describe-services --cluster "$CLUSTER" --services $SERVICES \
  --query 'services[].{service:serviceName,status:status,desired:desiredCount,running:runningCount,pending:pendingCount,taskDef:taskDefinition}' \
  --output table

log "Running tasks"
for svc in $SERVICES; do
  ids=$(running_tasks "$svc")
  [ -n "$ids" ] || { info "$svc: no running tasks"; continue; }
  aws ecs describe-tasks --cluster "$CLUSTER" --tasks $ids \
    --query "tasks[].{service:'$svc',task:taskArn,az:availabilityZone,status:lastStatus,health:healthStatus,started:startedAt}" \
    --output table | sed 's#arn:aws:ecs:[^/]*/[^/]*/##'
done

log "Load balancer target health"
for tg in "$TG_CATALOG" "$TG_ADMIN"; do
  arn=$(tg_arn "$tg")
  [ "$arn" != "None" ] || continue
  aws elbv2 describe-target-health --target-group-arn "$arn" \
    --query "TargetHealthDescriptions[].{targetGroup:'$tg',ip:Target.Id,port:Target.Port,state:TargetHealth.State}" --output table
done

log "RDS"
aws rds describe-db-instances --db-instance-identifier "$(db_instance)" \
  --query 'DBInstances[0].{id:DBInstanceIdentifier,engine:Engine,version:EngineVersion,class:DBInstanceClass,status:DBInstanceStatus,public:PubliclyAccessible,encrypted:StorageEncrypted,az:AvailabilityZone}' \
  --output table 2>/dev/null || info "No RDS instance $(db_instance)"

DNS=$(alb_dns)
log "URLs"
info "http://$DNS/"
info "http://$DNS/api/equipment"
info "http://$DNS/admin"
