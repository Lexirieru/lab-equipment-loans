#!/usr/bin/env bash
# Security tests: network isolation, IP restriction on /admin, read-only
# catalog, input validation, security headers and no secrets in the repo.
set -uo pipefail
source "$(dirname "$0")/common.sh"
header "3. SECURITY"

step "Security headers"
curl -s -D - -o /dev/null "$BASE/health" | grep -iE '^(x-content-type-options|x-frame-options|referrer-policy|x-powered-by)' | tr -d '\r'
curl -s -D - -o /dev/null "$BASE/health" | grep -qi '^x-powered-by'; check $((1-$?)) "X-Powered-By header removed"
curl -s -D - -o /dev/null "$BASE/health" | grep -qi '^x-content-type-options: nosniff'; check $? "X-Content-Type-Options: nosniff"

step "Catalog is read-only (writes blocked)"
req POST   "$BASE/api/equipment" '{"asset_code":"X","name":"hack"}'; expect 405 "POST to catalog blocked"
req DELETE "$BASE/api/equipment/1";                               expect 405 "DELETE to catalog blocked"

step "Input validation (SQL injection style ids, oversized body)"
req GET "$ADMIN/1%20OR%201=1";         expect 400 "id '1 OR 1=1' rejected"
req GET "$BASE/api/equipment/1;DROP%20TABLE%20equipment"; expect 400 "id with ';DROP TABLE' rejected"
BIG=$(head -c 20000 /dev/zero | tr '\0' a)
req POST "$ADMIN" "{\"asset_code\":\"BIG\",\"name\":\"$BIG\"}" >/dev/null; echo "HTTP $CODE"; expect 413 "20 KB body rejected (limit 10 KB)"

step "/admin restricted by source IP (ALB listener rule)"
LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$(alb_arn)" --query 'Listeners[0].ListenerArn' --output text)
RULE=$(aws elbv2 describe-rules --listener-arn "$LISTENER" --query "Rules[?Priority=='10'].RuleArn" --output text)
ALLOWED=$(state_get ADMIN_CIDRS)
echo "Allowed CIDRs now: $ALLOWED"
req GET "$BASE/admin/health"; expect 200 "allowed IP reaches /admin"
echo "Temporarily allowing only a documentation address (192.0.2.1/32) to prove the block..."
aws elbv2 modify-rule --rule-arn "$RULE" --conditions \
  '[{"Field":"path-pattern","PathPatternConfig":{"Values":["/admin","/admin/*"]}},{"Field":"source-ip","SourceIpConfig":{"Values":["192.0.2.1/32"]}}]' >/dev/null
# ALB rule changes reach every load balancer node within about a minute:
# wait for three 403s in a row (max 90 s) before testing.
ok=0; for i in $(seq 1 45); do
  sleep 2; c=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/admin/health")
  if [ "$c" = 403 ]; then ok=$((ok+1)); [ $ok -ge 3 ] && break; else ok=0; fi
done
echo "rule active after about $((i*2)) s"
req GET "$BASE/admin/api/equipment"; expect 403 "non-allowed IP gets 403 on /admin"
req GET "$BASE/api/equipment" >/dev/null; echo "HTTP $CODE"; expect 200 "public catalog still open"
CIDR_JSON=$(echo "$ALLOWED" | tr ',' '\n' | sed 's/.*/"&"/' | paste -sd, -)
aws elbv2 modify-rule --rule-arn "$RULE" --conditions \
  "[{\"Field\":\"path-pattern\",\"PathPatternConfig\":{\"Values\":[\"/admin\",\"/admin/*\"]}},{\"Field\":\"source-ip\",\"SourceIpConfig\":{\"Values\":[$CIDR_JSON]}}]" >/dev/null
echo "Rule restored to: $ALLOWED"

step "Network isolation"
TASK=$(running_tasks catalog-service | head -1)
ENI=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)
TASK_IP=$(aws ec2 describe-network-interfaces --network-interface-ids "$ENI" --query 'NetworkInterfaces[0].Association.PublicIp' --output text)
echo "\$ curl --max-time 5 http://$TASK_IP:8080/health   (task public IP, bypassing the ALB)"
c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$TASK_IP:8080/health"); echo "HTTP $c (000 = connection timed out)"
[ "$c" = 000 ]; check $? "container port not reachable from the internet (ECS SG allows only the ALB)"
DB_INST=$(db_instance)
PUB=$(aws rds describe-db-instances --db-instance-identifier "$DB_INST" --query 'DBInstances[0].PubliclyAccessible' --output text)
echo "RDS $DB_INST PubliclyAccessible = $PUB"; [ "$PUB" = False ]; check $? "RDS is not publicly accessible"
DB_SG=$(state_get DB_SG); ECS_SG=$(sg_id "$(vpc_id)" "$SG_ECS")
aws ec2 describe-security-groups --group-ids "$DB_SG" --query 'SecurityGroups[0].IpPermissions[?ToPort==`3306`].{port:ToPort,fromSG:UserIdGroupPairs[].GroupId|join(`,`,@),cidr:IpRanges[].CidrIp|join(`,`,@)}' --output table
aws ec2 describe-security-groups --group-ids "$DB_SG" --query 'SecurityGroups[0].IpPermissions[?ToPort==`3306`].UserIdGroupPairs[].GroupId' --output text | grep -q "$ECS_SG"
check $? "MySQL 3306 open to the ECS security group"
OPEN=$(aws ec2 describe-security-groups --group-ids "$DB_SG" \
  --query 'SecurityGroups[0].IpPermissions[?ToPort==`3306` || IpProtocol==`"-1"`].IpRanges[].CidrIp' --output text | tr '\t' '\n' | grep -x '0.0.0.0/0' || true)
if [ -n "$OPEN" ] && [ "$(state_get DB_SHARED)" = 1 ]; then
  printf '\033[33mWARN\033[0m %s\n' "shared lab database $DB_INST: its own security group still allows 0.0.0.0/0 (set by the lab, not by this project). It is not publicly accessible, so it is reachable only from inside the VPC."
else
  [ -z "$OPEN" ]; check $? "MySQL 3306 not open to 0.0.0.0/0"
fi

step "Least-privilege database users"
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$(db_instance)" --query 'DBInstances[0].Endpoint.Address' --output text)
RU=$(state_get READER_APP_USER); RP=$(state_get READER_APP_PASSWORD); AU=$(state_get ADMIN_APP_USER); AP=$(state_get ADMIN_APP_PASSWORD)
if command -v mysql >/dev/null && [ "$RU" = loans_reader ]; then
  echo "\$ mysql -u $RU -e 'SHOW GRANTS'"
  MYSQL_PWD="$RP" mysql -h "$DB_HOST" -u "$RU" -N -e "SHOW GRANTS" 2>&1
  echo "\$ mysql -u $RU -e 'INSERT INTO $DB_NAME.equipment ...'   (catalog-service login)"
  out=$(MYSQL_PWD="$RP" mysql -h "$DB_HOST" -u "$RU" -e "INSERT INTO $DB_NAME.equipment (asset_code,name) VALUES ('HACK','x')" 2>&1); echo "$out"
  echo "$out" | grep -q "command denied"; check $? "catalog-service DB user cannot write (SELECT only)"
  echo "\$ mysql -u $AU -e 'SHOW DATABASES'   (admin-service login)"
  dbs=$(MYSQL_PWD="$AP" mysql -h "$DB_HOST" -u "$AU" -N -e "SHOW DATABASES" 2>&1); echo "$dbs"
  ! echo "$dbs" | grep -qE '^(COFFEE|inventory)$'; check $? "admin-service DB user cannot see the lab's other databases"
else
  echo "skipped (no mysql client here, or the services use the master login)"
fi

step "No secrets committed to Git"
cd "$REPO_DIR"
HITS=$(git grep -nIE '(AKIA[0-9A-Z]{16}|aws_secret_access_key|BEGIN (RSA|OPENSSH) PRIVATE KEY|lab-password)' -- . ':!tests/03-security.sh' || true)
echo "${HITS:-no matches}"; [ -z "$HITS" ]; check $? "no access keys, private keys or default passwords in tracked files"
git check-ignore -q .env && git check-ignore -q infra/.state; check $? ".env and infra/.state are git-ignored"
summary
