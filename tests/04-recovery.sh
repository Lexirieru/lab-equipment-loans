#!/usr/bin/env bash
# Failure and recovery: kill one catalog task while a client keeps calling the
# site. The ALB routes around it and ECS starts a replacement automatically.
set -uo pipefail
source "$(dirname "$0")/common.sh"
header "4. FAILURE AND RECOVERY"
DURATION="${DURATION:-120}"

step "Before"
aws ecs describe-services --cluster "$CLUSTER" --services catalog-service \
  --query 'services[0].{desired:desiredCount,running:runningCount}' --output table
VICTIM=$(running_tasks catalog-service | head -1)
echo "Task to kill: $VICTIM"

step "Start a client that calls /api/equipment every second for ${DURATION}s"
LOG=$(mktemp)
( end=$((SECONDS+DURATION)); while [ $SECONDS -lt $end ]; do
    r=$(curl -s -o /dev/null -D - -w 'HTTP %{http_code}' --max-time 3 "$BASE/api/equipment" | tr -d '\r' | awk 'tolower($1)=="x-served-by:"{s=$2} /^HTTP [0-9]{3}$/{c=$0} END{print c" "s}')
    echo "$(date +%T) $r" | tee -a "$LOG"; sleep 1
  done ) &
CLIENT=$!
sleep 5

step "Simulate a crash: stop task $VICTIM"
echo "\$ aws ecs stop-task --cluster $CLUSTER --task $VICTIM --reason 'failure test'"
aws ecs stop-task --cluster "$CLUSTER" --task "$VICTIM" --reason "failure test" --query 'task.desiredStatus' --output text

step "Watch ECS replace it"
for i in $(seq 1 12); do
  sleep 10
  aws ecs describe-services --cluster "$CLUSTER" --services catalog-service \
    --query 'services[0].[runningCount,pendingCount]' --output text | awk -v t="$(date +%T)" '{print t" running="$1" pending="$2}'
done
wait $CLIENT

step "Service events (newest first)"
aws ecs describe-services --cluster "$CLUSTER" --services catalog-service \
  --query 'services[0].events[0:6].[createdAt,message]' --output text

step "Results"
TOTAL=$(grep -c HTTP "$LOG"); OK=$(grep -c 'HTTP 200' "$LOG")
echo "Requests: $TOTAL, HTTP 200: $OK, other: $((TOTAL-OK))"
echo "Instances that answered:"; awk '{print $4}' "$LOG" | sort | uniq -c
AFTER=$(running_tasks catalog-service)
echo "Running tasks now:"; echo "$AFTER"
echo "$AFTER" | grep -q "$VICTIM"; check $((1-$?)) "killed task is gone"
[ "$(echo "$AFTER" | grep -c .)" -ge 2 ]; check $? "service back to 2 running tasks"
[ $((TOTAL-OK)) -le 3 ]; check $? "site stayed available during the failure (at most 3 failed requests)"
rm -f "$LOG"
summary
