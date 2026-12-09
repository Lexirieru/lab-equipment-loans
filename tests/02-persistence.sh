#!/usr/bin/env bash
# Data persistence: data lives in RDS, not in the containers. We write a record,
# replace EVERY task of both services, then read the record back.
set -uo pipefail
source "$(dirname "$0")/common.sh"
header "2. DATA PERSISTENCE"
CODE_TAG="PERSIST-$(date +%s)"

step "Write a record"
req POST "$ADMIN" "{\"asset_code\":\"$CODE_TAG\",\"name\":\"Raspberry Pi 5 (persistence test)\",\"category\":\"Embedded\"}"
expect 201 "record created"
ID=$(json_id "$BODY")

step "Tasks before"
BEFORE=$(for s in $SERVICES; do running_tasks "$s"; done | sort)
echo "$BEFORE"

step "Replace all containers (force new deployment of both services)"
for s in $SERVICES; do
  echo "\$ aws ecs update-service --cluster $CLUSTER --service $s --force-new-deployment"
  aws ecs update-service --cluster "$CLUSTER" --service "$s" --force-new-deployment --query 'service.serviceName' --output text
done
echo "Waiting until both services are stable on new tasks (2 to 4 minutes)..."
aws ecs wait services-stable --cluster "$CLUSTER" --services $SERVICES

step "Tasks after"
AFTER=$(for s in $SERVICES; do running_tasks "$s"; done | sort)
echo "$AFTER"
[ -z "$(comm -12 <(echo "$BEFORE") <(echo "$AFTER"))" ]; check $? "every task was replaced (no task ID in common)"

step "Read the record back from the new containers"
req GET "$ADMIN/$ID";            expect 200 "record $ID survives via admin-service"
echo "$BODY" | grep -q "$CODE_TAG"; check $? "asset_code $CODE_TAG unchanged"
req GET "$BASE/api/equipment/$ID"; expect 200 "record $ID visible via catalog-service"

step "Clean up the test record"
req DELETE "$ADMIN/$ID"; expect 204 "test record deleted"
summary
