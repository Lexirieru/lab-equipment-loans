#!/usr/bin/env bash
# Helpers shared by the test scripts. Every test prints the request, the HTTP
# code and a PASS/FAIL line, so the terminal output itself is the evidence.
source "$(dirname "${BASH_SOURCE[0]}")/../infra/lib.sh"

BASE="${BASE_URL:-$(base_url)}"
ADMIN="$BASE/admin/api/equipment"
PASS=0; FAIL=0
EVIDENCE_DIR="$REPO_DIR/evidence"; mkdir -p "$EVIDENCE_DIR"

header() {
  printf '\n\033[1m############ %s ############\033[0m\n' "$1"
  echo "Target : $BASE"
  echo "Date   : $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "Client : $(curl -s --max-time 3 https://checkip.amazonaws.com | tr -d '[:space:]')"
}
step() { printf '\n--- %s\n' "$*"; }

# req METHOD URL [JSON body]  -> sets CODE, BODY, SERVED_BY
req() {
  local method=$1 url=$2 data=${3:-} out
  out=$(mktemp)
  if [ -n "$data" ]; then
    echo "\$ curl -X $method $url -d '$data'"
    CODE=$(curl -s -o "$out" -D "$out.h" -w '%{http_code}' --max-time 10 -X "$method" "$url" -H 'Content-Type: application/json' -d "$data")
  else
    echo "\$ curl -X $method $url"
    CODE=$(curl -s -o "$out" -D "$out.h" -w '%{http_code}' --max-time 10 -X "$method" "$url")
  fi
  BODY=$(cat "$out")
  SERVED_BY=$(grep -i '^x-served-by:' "$out.h" | cut -d' ' -f2- | tr -d '\r')
  rm -f "$out" "$out.h"
  echo "HTTP $CODE${SERVED_BY:+  (served by $SERVED_BY)}"
  [ -z "$BODY" ] || echo "$BODY" | head -c 600; echo
}

expect() { # expected-code description
  if [ "$CODE" = "$1" ]; then PASS=$((PASS+1)); printf '\033[32mPASS\033[0m %s (HTTP %s)\n' "$2" "$CODE"
  else FAIL=$((FAIL+1)); printf '\033[31mFAIL\033[0m %s (expected %s, got %s)\n' "$2" "$1" "$CODE"; fi
}
check() { # condition-result(0/1) description
  if [ "$1" = 0 ]; then PASS=$((PASS+1)); printf '\033[32mPASS\033[0m %s\n' "$2"
  else FAIL=$((FAIL+1)); printf '\033[31mFAIL\033[0m %s\n' "$2"; fi
}
json_id() { echo "$1" | sed -n 's/.*"id":\([0-9]*\).*/\1/p' | head -1; }

summary() {
  printf '\n\033[1mResult: %d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
  [ "$FAIL" = 0 ]
}
