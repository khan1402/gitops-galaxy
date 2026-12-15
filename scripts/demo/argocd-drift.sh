#!/usr/bin/env bash
# argocd-drift.sh - review demo: ArgoCD detects a manual change (drift) and reverts it.
#
# Runs on the WSL laptop (kubectl connected to the cluster):
#   bash scripts/demo/argocd-drift.sh
#
# Makes two changes by hand in app-dev that are NOT in Git, one after the other:
#   drift 1: edits a value in the frontend ConfigMap (BACKEND_URL)
#   drift 2: deletes the backend Service
# For each drift it waits for ArgoCD's reaction and shows that ArgoCD
#   - notices the drift (Application status Synced -> OutOfSync)
#   - starts an automated sync on its own (selfHeal: true)
#   - restores the object exactly as in Git
#   - applies ONLY the drifted object, not the whole chart (ApplyOutOfSyncOnly=true)
# Why one drift at a time: ArgoCD keeps only the LAST sync operation in the
# Application status. Two drifts at once are often healed by two separate
# syncs a few seconds apart, and the first one's result is then gone.
# Healing them one by one lets the script check every sync it caused.
# Nothing has to be cleaned up afterwards: ArgoCD already did it.
# Finishes in about 15-25 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq

NS="app-dev"
APP="app-dev"
CM=gitops-galaxy-frontend
SVC=gitops-galaxy-backend
TIMEOUT=20          # seconds to wait for each self-heal

app_state() {
  kubectl get application "$APP" -n argocd \
    -o jsonpath='{.status.sync.status}/{.status.health.status} operation={.status.operationState.phase}'
}
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Condition functions used while waiting (exit 0 = object is back as in Git).
cm_restored()  { [[ "$(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.BACKEND_URL}' 2>/dev/null)" == "$want_url" ]]; }
svc_restored() {
  local uid
  uid="$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  [[ -n "$uid" && "$uid" != "$old_uid" ]]
}

# heal_and_check <expected Kind/name> <restored-function> <time of the drift>
#   Waits until the object is restored AND a sync that started after the
#   drift has Succeeded, then checks what exactly that sync applied.
heal_and_check() {
  local expected="$1" restored="$2" t="$3" i ok=1 started state applied
  for ((i = 1; i <= TIMEOUT; i++)); do
    sleep 1
    started="$(kubectl get application "$APP" -n argocd -o jsonpath='{.status.operationState.startedAt}')"
    state="$(app_state)"
    printf '  %2d s  app=%s\n' "$i" "$state"
    if "$restored" && [[ "$started" > "$t" && "$state" == "Synced/Healthy operation=Succeeded" ]]; then
      ok=0
      break
    fi
  done
  check "$ok" "ArgoCD self-healed $expected (sync started $started)"
  echo "  The self-heal sync applied:"
  kubectl get application "$APP" -n argocd -o json | jq -r '.status.operationState.syncResult.resources[]?
    | "    \(.kind)/\(.name)  \(.status // .hookPhase)  \(.message // "")"'
  applied="$(kubectl get application "$APP" -n argocd -o json \
    | jq -r '[.status.operationState.syncResult.resources[]? | select(.hookType == null) | "\(.kind)/\(.name)"] | sort | join(",")')"
  verify "only the drifted object was applied: '$applied' (chart has $total objects)" \
    test "$applied" = "$expected"
}

step "Starting point: $APP in Git state"
wait_synced_healthy "$APP" >/dev/null
run kubectl get application "$APP" -n argocd
state="$(app_state)"
verify "$APP starts Synced/Healthy ($state)" grep -q '^Synced/Healthy' <<<"$state"
want_url="$(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.BACKEND_URL}')"
old_uid="$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}')"
total="$(kubectl get application "$APP" -n argocd -o json | jq '[.status.resources[] | select(.hook != true)] | length')"
echo "ConfigMap $CM: BACKEND_URL=$want_url"
echo "Service   $SVC: uid=$old_uid"
echo "Objects managed by $APP: $total"

# Every sync ArgoCD starts from here on happens after T0.
T0="$(now_utc)"
sleep 1

step "Drift 1: change a ConfigMap value by hand"
run kubectl patch configmap "$CM" -n "$NS" --type merge -p '{"data":{"BACKEND_URL":"http://drifted-by-hand:3000"}}'
heal_and_check "ConfigMap/$CM" cm_restored "$T0"
echo "  BACKEND_URL now: $(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.BACKEND_URL}')"

T1="$(now_utc)"
sleep 1
step "Drift 2: delete a Service by hand"
run kubectl delete service "$SVC" -n "$NS" --wait=false
heal_and_check "Service/$SVC" svc_restored "$T1"
echo "  Service $SVC: old uid=$old_uid  new uid=$(kubectl get service "$SVC" -n "$NS" -o jsonpath='{.metadata.uid}' 2>/dev/null)"

step "ArgoCD events of $APP since the first change"
ev_json="$(kubectl get events -n argocd -o json \
  --field-selector involvedObject.kind=Application,involvedObject.name="$APP" \
| jq --arg t0 "$T0" '[.items[] | select((.lastTimestamp // .eventTime // "") >= $t0)] | sort_by(.lastTimestamp // .eventTime)')"
events="$(jq -r '.[] | "\(.lastTimestamp // .eventTime)  \(.reason): \(.message)\(if (.count // 1) > 1 then "  (x\(.count))" else "" end)"' <<<"$ev_json")"
echo "$events"
verify "drift was detected (event 'Synced -> OutOfSync')" grep -q 'Synced -> OutOfSync' <<<"$events"
# Kubernetes may merge identical events into one with a count, so add up the counts.
syncs="$(jq '[.[] | select(.message | test("Initiated automated sync")) | (.count // 1)] | add // 0' <<<"$ev_json")"
verify "syncs were started automatically, no manual step ($syncs automated syncs)" test "$syncs" -ge 2

finish
