#!/usr/bin/env bash
# Runs all four test suites and saves each output in evidence/ for the report.
set -uo pipefail
cd "$(dirname "$0")"
mkdir -p ../evidence
status=0
for t in 01-api 02-persistence 03-security 04-recovery; do
  ./$t.sh 2>&1 | tee "../evidence/$t.txt"; [ "${PIPESTATUS[0]}" = 0 ] || status=1
done
echo; echo "Saved: evidence/01-api.txt ... evidence/04-recovery.txt"
exit $status
