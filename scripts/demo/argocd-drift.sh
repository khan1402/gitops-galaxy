#!/usr/bin/env bash
# argocd-drift.sh - review demo: ArgoCD detects a manual change (drift) and reverts it.
#
# Runs on the WSL laptop (kubectl connected to the cluster):
#   bash scripts/demo/argocd-drift.sh
#
# Makes two changes by hand in app-dev that are NOT in Git:
#   1. edits a value in the frontend ConfigMap (BACKEND_URL)
#   2. deletes the backend Service
# Then shows that ArgoCD
#   - notices the drift (Application status Synced -> OutOfSync)
#   - starts an automated sync on its own (selfHeal: true)
#   - restores both objects exactly as in Git
#   - applies ONLY the two drifted objects (ApplyOutOfSyncOnly=true),
#     not the whole chart
# Nothing has to be cleaned up afterwards: ArgoCD already did it.
# Finishes in about 20-30 s (most of it is the release-check PostSync hook).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq

NS=app-dev
APP=app-dev
CM=gitops-galaxy-frontend
SVC=gitops-galaxy-backend
TIMEOUT=45

app_state() {
  kubectl get application "$APP" -n argocd \
    -o jsonpath='{.status.sync.status}/{.status.health.status} operation={.status.operationState.phase}'
}

step "Starting point: $APP in Git state"
run kubectl get application "$APP" -n argocd
state="$(app_state)"
verify "$APP starts Synced/Healthy ($state)" grep -q '^Synced/Healthy' <<<"$state"
want_url="$(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.BACKEND_URL}')"
old_uid="$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}')"
echo "ConfigMap $CM: BACKEND_URL=$want_url"
echo "Service   $SVC: uid=$old_uid"

# Everything ArgoCD does from here on happens after t0.
T0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
sleep 1

step "Drift: manual changes that are not in Git"
run kubectl patch configmap "$CM" -n "$NS" --type merge -p '{"data":{"BACKEND_URL":"http://drifted-by-hand:3000"}}'
run kubectl delete service "$SVC" -n "$NS" --wait=false
echo "Application right after the change: $(app_state)"

step "Waiting for ArgoCD self-heal (max $TIMEOUT s)"
healed=1
for ((i = 0; i < TIMEOUT; i++)); do
  url="$(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.BACKEND_URL}' 2>/dev/null || true)"
  uid="$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  started="$(kubectl get application "$APP" -n argocd -o jsonpath='{.status.operationState.startedAt}')"
  state="$(app_state)"
  printf '  %2d s  BACKEND_URL=%-40s service=%-8s app=%s\n' "$i" "${url:-?}" "${uid:+present}" "$state"
  if [[ "$url" == "$want_url" && -n "$uid" && "$started" > "$T0" \
        && "$state" == "Synced/Healthy operation=Succeeded" ]]; then
    healed=0
    break
  fi
  sleep 1
done
check "$healed" "ArgoCD reverted the drift and the sync Succeeded"

step "ArgoCD events of $APP since the change"
EVENTS="$(mktemp)"
trap 'rm -f "$EVENTS"' EXIT
kubectl get events -n argocd -o json \
  --field-selector involvedObject.kind=Application,involvedObject.name="$APP" \
| jq -r --arg t0 "$T0" '.items[]
    | select((.lastTimestamp // .eventTime // "") >= $t0)
    | "\(.lastTimestamp // .eventTime)  \(.reason): \(.message)"' >"$EVENTS"
cat "$EVENTS"
events="$(cat "$EVENTS")"
verify "drift was detected (event 'Synced -> OutOfSync')" grep -q 'Synced -> OutOfSync' <<<"$events"
verify "sync started automatically (event 'Initiated automated sync')" grep -q 'Initiated automated sync' <<<"$events"

step "What the self-heal sync applied (ApplyOutOfSyncOnly)"
result="$(kubectl get application "$APP" -n argocd -o json)"
jq -r '.status.operationState.syncResult.resources[]
       | "  \(.kind)/\(.name)  phase=\(.syncPhase // "Sync")  \(.status // .hookPhase)  \(.message // "")"' <<<"$result"
applied="$(jq -r '[.status.operationState.syncResult.resources[] | select(.hookType == null) | "\(.kind)/\(.name)"] | sort | join(",")' <<<"$result")"
echo "Non-hook resources applied: $applied"
verify "only the two drifted objects were applied, not the whole chart" \
  test "$applied" = "ConfigMap/$CM,Service/$SVC"
new_uid="$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
echo "Service $SVC: old uid=$old_uid  new uid=${new_uid:-none}"
recreated() { [[ -n "$1" && "$1" != "$2" ]]; }
verify "the deleted Service was re-created (new uid)" recreated "$new_uid" "$old_uid"

finish
