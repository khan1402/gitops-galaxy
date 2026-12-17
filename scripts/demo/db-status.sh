#!/usr/bin/env bash
# db-status.sh - review demo: the database is deployed and all its pods run.
#
# Runs on the WSL laptop (kubectl connected to the cluster), read-only:
#   bash scripts/demo/db-status.sh
#
# The database itself is deployed by ArgoCD (Applications "cnpg-operator" and
# "database"); this script only reads its state.
#
# Shows the CloudNativePG operator, the PostgreSQL "Cluster", its pods, its
# volume (PVC) and the three environment databases, then checks:
#   - the operator Deployment is available
#   - the Cluster reports "Cluster in healthy state" with all instances ready
#   - every pod of the Cluster is Ready
#   - the data volume (PVC) is Bound
#   - the Database objects for app_staging and app_prod are applied
# Finishes in a few seconds.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl

NS=database
CLUSTER=galaxy-db

step "CloudNativePG operator (deployed from the cloudnative-pg Helm chart)"
run kubectl get deployment -n "$NS" -l app.kubernetes.io/name=cloudnative-pg
verify "operator Deployment is Available" \
  kubectl wait deployment -n "$NS" -l app.kubernetes.io/name=cloudnative-pg \
    --for=condition=Available --timeout=5s

step "PostgreSQL cluster (deployed from the cluster Helm chart)"
run kubectl get cluster "$CLUSTER" -n "$NS"
phase="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.status.phase}' || true)"
want="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.spec.instances}' || true)"
ready="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.status.readyInstances}' || true)"
verify "Cluster status: '$phase'" test "$phase" = "Cluster in healthy state"
verify "ready instances: ${ready:-0} of $want" test "${ready:-0}" = "$want"

step "Pods and volume"
run kubectl get pods -n "$NS" -l cnpg.io/cluster="$CLUSTER" -o wide
primary="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.status.currentPrimary}' || true)"
echo "Primary (read-write) instance: $primary"
verify "all PostgreSQL pods are Ready" \
  kubectl wait pod -n "$NS" -l cnpg.io/cluster="$CLUSTER",cnpg.io/podRole=instance \
    --for=condition=Ready --timeout=5s
run kubectl get pvc -n "$NS" -l cnpg.io/cluster="$CLUSTER"
pvc_phases="$(kubectl get pvc -n "$NS" -l cnpg.io/cluster="$CLUSTER" -o jsonpath='{.items[*].status.phase}' 2>/dev/null || true)"
# PASS only if there is at least one PVC and every PVC is Bound.
all_bound() { [[ -n "$1" ]] && ! grep -qvx Bound <<<"${1// /$'\n'}"; }
verify "data volume(s) Bound: ${pvc_phases:-none}" all_bound "$pvc_phases"

step "One database per environment"
run kubectl get databases.postgresql.cnpg.io -n "$NS"
for db in app-staging app-prod; do
  applied="$(kubectl get databases.postgresql.cnpg.io "$CLUSTER-$db" -n "$NS" -o jsonpath='{.status.applied}' 2>/dev/null || true)"
  verify "Database object $CLUSTER-$db applied" test "$applied" = "true"
done
echo "Databases inside PostgreSQL:"
run kubectl exec -n "$NS" "$primary" -c postgres -- \
  psql -X -q -t -A -c "SELECT datname || '  (owner ' || pg_get_userbyid(datdba) || ')' FROM pg_database WHERE datname LIKE 'app_%' ORDER BY 1;"

finish
