#!/usr/bin/env bash
# db-persistence.sh - review demo: data survives the loss of the database pod.
#
# Runs on the WSL laptop (kubectl connected to the cluster):
#   bash scripts/demo/db-persistence.sh
#
# Steps:
#   1. insert a row with a unique marker into the app_dev database
#   2. delete the PostgreSQL pod (the volume, PVC galaxy-db-1, stays)
#   3. wait until the operator has started a NEW pod on the SAME volume
#   4. read the row back - PASS if it is still there
# Proof printed: old and new pod UID (different = really a new pod) and the
# PVC UID (the same = the same volume). Usually done in 20-40 s.
#
# SQL runs inside the pod (kubectl exec ... psql) as the local "postgres"
# admin user, which PostgreSQL trusts on the pod's own socket. No password
# leaves the cluster.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl

NS=database
CLUSTER=galaxy-db
DB=app_dev
WAIT=50             # max seconds for the new pod to become Ready

pod="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.status.currentPrimary}')"
[[ -n "$pod" ]] || { echo "ERROR: cluster $CLUSTER not found in namespace $NS"; exit 1; }

# sql <statement>: run one statement in the app_dev database, print plain values.
sql() {
  kubectl exec -n "$NS" "$pod" -c postgres -- \
    psql -X -q -v ON_ERROR_STOP=1 -t -A -d "$DB" -c "$1"
}

marker="persist-$(date -u +%Y%m%dT%H%M%SZ)"
old_uid="$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.metadata.uid}')"
pvc_uid_before="$(kubectl get pvc "$pod" -n "$NS" -o jsonpath='{.metadata.uid}')"

step "Insert test data into $DB (pod $pod)"
sql "CREATE TABLE IF NOT EXISTS persistence_demo (
       id serial PRIMARY KEY, marker text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());"
sql "INSERT INTO persistence_demo (marker) VALUES ('$marker');"
echo "inserted marker: $marker"
echo "rows now: $(sql 'SELECT count(*) FROM persistence_demo;')"
echo "pod UID before: $old_uid"
echo "PVC UID before: $pvc_uid_before"

step "Delete the database pod"
run kubectl delete pod "$pod" -n "$NS" --wait=true

step "Wait for the operator to start a new pod on the same volume (max ${WAIT} s)"
new_uid=""
for ((i = 0; i < WAIT; i += 2)); do
  new_uid="$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  ready="$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [[ -n "$new_uid" && "$new_uid" != "$old_uid" && "$ready" == "True" ]]; then break; fi
  sleep 2
done
run kubectl get pod "$pod" -n "$NS" -o wide
pvc_uid_after="$(kubectl get pvc "$pod" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
echo "pod UID after:  ${new_uid:-none}"
echo "PVC UID after:  ${pvc_uid_after:-none}"

step "Read the data back from the new pod"
found="$(sql "SELECT count(*) FROM persistence_demo WHERE marker = '$marker';" 2>&1 || true)"
echo "rows with marker $marker: $found"

step "Checks"
verify "a NEW pod was created (UID changed)" test -n "$new_uid" -a "$new_uid" != "$old_uid"
verify "the new pod is Ready" kubectl wait pod "$pod" -n "$NS" --for=condition=Ready --timeout=5s
verify "the SAME volume was reused (PVC UID unchanged)" test "$pvc_uid_after" = "$pvc_uid_before"
verify "the row inserted before the restart is still there" test "$found" = "1"

finish
