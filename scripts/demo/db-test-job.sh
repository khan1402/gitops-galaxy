#!/usr/bin/env bash
# db-test-job.sh - review demo: a Kubernetes Job connects to the database and
# runs basic operations (connect, create table, insert, select).
#
# Runs on the WSL laptop (kubectl connected to the cluster):
#   bash scripts/demo/db-test-job.sh
#
# The same Job (database/test-job.yaml) also runs automatically as an ArgoCD
# PostSync hook after every sync of the "database" Application. This script
# starts a fresh run on demand: it deletes the previous Job (if any), creates
# it again from the file, waits until it succeeds or fails, and prints its log.
# Usually done in 10-20 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl

NS=database
JOB=galaxy-db-test
TIMEOUT=50          # seconds to wait for the Job; keeps the demo under 60 s

step "Start a fresh run of the test Job"
run kubectl delete job "$JOB" -n "$NS" --ignore-not-found --wait=true
run kubectl create -f "$ROOT/database/test-job.yaml"

step "Wait for the Job to finish (max ${TIMEOUT} s)"
result="timeout"
for ((i = 0; i < TIMEOUT; i += 2)); do
  succeeded="$(kubectl get job "$JOB" -n "$NS" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
  failed="$(kubectl get job "$JOB" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)"
  if [[ "${succeeded:-0}" -ge 1 ]]; then result=complete; break; fi
  if [[ "$failed" == "True" ]]; then result=failed; break; fi
  sleep 2
done
run kubectl get job "$JOB" -n "$NS"
run kubectl get pods -n "$NS" -l job-name="$JOB"

step "Job log"
log="$(kubectl logs "job/$JOB" -n "$NS" 2>&1 || true)"
echo "$log"

step "Checks"
verify "Job finished with status: $result" test "$result" = complete
verify "log shows a successful connection" grep -q "connected: PostgreSQL" <<<"$log"
verify "log shows create, insert and read back" grep -q "read back: job-run-" <<<"$log"
verify "log ends with RESULT: PASS" grep -q "^RESULT: PASS" <<<"$log"

finish
