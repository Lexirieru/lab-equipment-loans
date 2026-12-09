#!/usr/bin/env bash
# Functional test of every endpoint through the load balancer.
set -uo pipefail
source "$(dirname "$0")/common.sh"
header "1. API FUNCTIONALITY"
CODE_TAG="API-$(date +%s)"

step "Health checks (both services)"
req GET "$BASE/health";        expect 200 "catalog-service /health"
req GET "$BASE/admin/health";  expect 200 "admin-service /admin/health"

step "Pages"
req GET "$BASE/" >/dev/null;       echo "HTTP $CODE"; expect 200 "catalog page /"
req GET "$BASE/admin" >/dev/null;  echo "HTTP $CODE"; expect 200 "admin page /admin"
req GET "$BASE/docs/" >/dev/null;  echo "HTTP $CODE"; expect 200 "Swagger UI /docs"
req GET "$BASE/docs/openapi.json" >/dev/null; echo "HTTP $CODE"; expect 200 "OpenAPI spec /docs/openapi.json"

step "CREATE  POST /admin/api/equipment"
req POST "$ADMIN" "{\"asset_code\":\"$CODE_TAG\",\"name\":\"Oscilloscope Rigol DS1054Z\",\"category\":\"Measurement\",\"location\":\"Lab Elektronika\"}"
expect 201 "create item"
ID=$(json_id "$BODY")

step "READ    GET /admin/api/equipment/$ID and list"
req GET "$ADMIN/$ID";  expect 200 "read item $ID"
req GET "$ADMIN" >/dev/null; echo "HTTP $CODE"; expect 200 "list items (admin)"

step "UPDATE  PUT /admin/api/equipment/$ID (borrow it)"
req PUT "$ADMIN/$ID" '{"status":"borrowed","borrower_name":"Axel","due_date":"2026-12-17"}'
expect 200 "lend item"

step "Catalog (public, read-only, borrower hidden)"
req GET "$BASE/api/equipment/$ID"; expect 200 "catalog shows item $ID"
echo "$BODY" | grep -q borrower_name; check $((1-$?)) "catalog does not expose borrower_name"
req GET "$BASE/api/equipment" >/dev/null; echo "HTTP $CODE"; expect 200 "catalog list"

step "Validation"
req POST "$ADMIN" '{"name":"no asset code"}';           expect 400 "missing asset_code rejected"
req PUT "$ADMIN/$ID" '{"status":"borrowed","borrower_name":""}'; expect 400 "borrowed without borrower rejected"
req POST "$ADMIN" "{\"asset_code\":\"$CODE_TAG\",\"name\":\"duplicate\"}"; expect 409 "duplicate asset_code rejected"

step "DELETE  DELETE /admin/api/equipment/$ID"
req DELETE "$ADMIN/$ID"; expect 204 "delete item"
req GET "$ADMIN/$ID";    expect 404 "item is gone"

step "Load balancing (10 requests to /health)"
for i in $(seq 1 10); do curl -s -D - -o /dev/null "$BASE/health" | grep -i '^x-served-by' | tr -d '\r'; done | sort | uniq -c
summary
