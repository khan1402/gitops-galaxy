#!/usr/bin/env bash
# helm-rollback.sh - review demo: deploy a broken version, then helm rollback.
#
# Runs on the WSL laptop (helm + kubectl connected to the cluster):
#   bash scripts/demo/helm-rollback.sh
#
# Namespace "helm-demo", release "gitops-galaxy", plain helm CLI - NOT ArgoCD.
# Why: ArgoCD renders a chart with "helm template" and applies the result
# itself, so an ArgoCD-managed app has no Helm release and no Helm revisions
# to roll back. (With ArgoCD, a rollback means going back to an earlier Git
# state; that is shown with the ArgoCD demos.)
#
# Steps:
#   1. make sure a healthy release is deployed (the current one if it is
#      healthy, otherwise the base values with version 1.0.0) and remember its
#      revision number = the "stable" revision
#   2. deploy a BROKEN version: the backend's readiness probe asks for a path
#      the app does not have, so the new backend pod never becomes Ready.
#      "helm upgrade --wait" gives up after 25 s and marks the release failed.
#      Users are not affected meanwhile: the rolling update (maxUnavailable 0)
#      keeps the old pod serving until a new one is ready, which never happens.
#   3. helm rollback to the stable revision
#   4. prove it: the rendered manifest equals the stable revision, every pod
#      is Ready, the broken pod is gone and the app answers again
# Usually done in 45-55 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need helm kubectl curl

NS=helm-demo
REL=gitops-galaxy
BASE="$ROOT/scripts/demo/helm-demo-values.yaml"
URL="http://helm-demo.192.168.0.122.nip.io"
BROKEN_PATH=/broken-readiness

status_of() { helm status "$REL" -n "$NS" | awk '/^STATUS:/ {print $2}'; }
revision_of() { helm status "$REL" -n "$NS" | awk '/^REVISION:/ {print $2}'; }
readiness_path() {
  kubectl get deployment gitops-galaxy-backend -n "$NS" \
    -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}'
}
pods() { run kubectl get pods -n "$NS" -l app.kubernetes.io/instance="$REL" -L app.kubernetes.io/version; }

step "Stable release"
if [[ "$(status_of 2>/dev/null || true)" == "deployed" && "$(readiness_path 2>/dev/null || true)" == "/health" ]]; then
  echo "release is deployed and healthy - using it as the stable version"
else
  run helm upgrade --install "$REL" "$CHART" -n "$NS" -f "$BASE" --reset-values --wait --timeout 40s
fi
stable_rev="$(revision_of)"
echo "stable revision: $stable_rev   status: $(status_of)   readiness path: $(readiness_path)"
pods

step "Deploy a BROKEN version (readiness probe can never pass)"
broken_rc=0
run_broken() {
  helm upgrade "$REL" "$CHART" -n "$NS" -f "$BASE" \
    --set backend.readinessProbe.httpGet.path="$BROKEN_PATH" \
    --wait --timeout 25s
}
printf '%s$ helm upgrade %s ... --set backend.readinessProbe.httpGet.path=%s --wait --timeout 25s%s\n' \
  "$C_DIM" "$REL" "$BROKEN_PATH" "$C_OFF"
run_broken || broken_rc=$?
echo "helm upgrade exit code: $broken_rc   release status now: $(status_of)"
pods
echo "Why the new backend pod is not Ready (its events):"
kubectl get events -n "$NS" --field-selector reason=Unhealthy --sort-by=.lastTimestamp 2>/dev/null \
  | grep -i readiness | tail -2 || true
echo "Meanwhile users still get the OLD version (maxUnavailable 0):"
run curl -s -m 5 "$URL/health"; echo

step "Roll back to the stable revision $stable_rev"
run helm rollback "$REL" "$stable_rev" -n "$NS" --wait --timeout 25s
run helm history "$REL" -n "$NS" --max 4
pods

step "Checks"
verify "the broken upgrade failed (helm exit code $broken_rc)" test "$broken_rc" -ne 0
verify "release status is deployed again" test "$(status_of)" = "deployed"
verify "live manifest is identical to stable revision $stable_rev" \
  cmp -s <(helm get manifest "$REL" -n "$NS" --revision "$stable_rev") <(helm get manifest "$REL" -n "$NS")
verify "backend readiness probe is back to /health" test "$(readiness_path)" = "/health"
# "rollout status" is complete only when every pod of the current version is
# Ready AND the pods of the broken version are gone.
verify "backend rollout complete (broken pod replaced by the stable one)" \
  kubectl rollout status deployment/gitops-galaxy-backend -n "$NS" --timeout=15s
verify "frontend rollout complete" \
  kubectl rollout status deployment/gitops-galaxy-frontend -n "$NS" --timeout=10s
verify "the app answers through the Ingress" curl -sf -m 5 -o /dev/null "$URL/"

finish
