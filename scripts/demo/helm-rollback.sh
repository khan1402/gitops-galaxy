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
#   1. stable revision: the current release if it is deployed and healthy
#      (for example 0.9.0 after helm-values-demo.sh), otherwise the base values
#      (version 1.0.0). Its revision number, images and page are recorded.
#   2. BROKEN revision = the stable revision's values (--reuse-values) plus ONE
#      change: the backend's readiness probe asks for a path the app does not
#      have, so the new backend pod never becomes Ready. "helm upgrade --wait"
#      gives up after 25 s and marks the release failed. The diff between the
#      two revisions is printed to prove nothing else changed.
#      Users are not affected: the rolling update (maxUnavailable 0) keeps the
#      stable pod serving, and the page still shows the stable versions.
#   3. helm rollback to the stable revision
#   4. prove it: the live manifest equals the stable revision, the broken pod
#      is gone, the images and the page are the stable ones again
# Usually done in 40-50 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need helm kubectl curl

NS=helm-demo
REL=gitops-galaxy
BASE="$ROOT/scripts/demo/helm-demo-values.yaml"
URL="http://helm-demo.192.168.0.122.nip.io/"
BROKEN_PATH=/broken-readiness
C0='.spec.template.spec.containers[0]'

status_of() { helm status "$REL" -n "$NS" 2>/dev/null | awk '/^STATUS:/ {print $2}' || true; }
revision_of() { helm status "$REL" -n "$NS" | awk '/^REVISION:/ {print $2}'; }
jp() { kubectl get -n "$NS" "deployment/$1" -o jsonpath="$2" 2>/dev/null || true; }
readiness_path() { jp gitops-galaxy-backend "{$C0.readinessProbe.httpGet.path}"; }
images() { echo "$(jp gitops-galaxy-backend "{$C0.image}") $(jp gitops-galaxy-frontend "{$C0.image}")"; }
pods() { run kubectl get pods -n "$NS" -l app.kubernetes.io/instance="$REL" -L app.kubernetes.io/version; }

step "Stable revision"
if [[ "$(status_of)" == "deployed" && "$(readiness_path)" == "/health" ]]; then
  echo "release is deployed and healthy - using it as the stable revision"
else
  run helm upgrade --install "$REL" "$CHART" -n "$NS" -f "$BASE" --reset-values --wait --timeout 40s
fi
stable_rev="$(revision_of)"
stable_images="$(images)"
stable_page="$(page_versions "$URL")"
echo "stable revision: $stable_rev"
echo "images:          $stable_images"
echo "page:            $stable_page"
pods

step "Deploy a BROKEN revision: stable values + a readiness probe that can never pass"
broken_rc=0
run helm upgrade "$REL" "$CHART" -n "$NS" --reuse-values \
  --set backend.readinessProbe.httpGet.path="$BROKEN_PATH" \
  --wait --timeout 25s || broken_rc=$?
# "run" shows a failure but returns 0, so read the real exit code from Helm's status.
[[ "$(status_of)" == "failed" ]] && broken_rc=1
broken_rev="$(revision_of)"
echo "release status now: $(status_of) (revision $broken_rev)"

echo "The ONLY difference between revision $stable_rev and $broken_rev:"
rev_diff="$(diff <(helm get manifest "$REL" -n "$NS" --revision "$stable_rev") \
                 <(helm get manifest "$REL" -n "$NS" --revision "$broken_rev") || true)"
echo "$rev_diff"

pods
broken_pod="$(newest_pod "$NS" "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=backend")"
echo "Why the new backend pod $broken_pod is not Ready (its own events only):"
run kubectl get events -n "$NS" \
  --field-selector "involvedObject.name=$broken_pod,reason=Unhealthy" \
  -o custom-columns=LAST:.lastTimestamp,COUNT:.count,MESSAGE:.message
broken_ready="$(kubectl get pod "$broken_pod" -n "$NS" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
during_images="$(images)"
during_page="$(page_versions "$URL")"
echo "Users meanwhile (maxUnavailable 0 keeps the stable pod serving):"
echo "  page now:    $during_page"
echo "  page stable: $stable_page"

step "Roll back to the stable revision $stable_rev"
run helm rollback "$REL" "$stable_rev" -n "$NS" --wait --timeout 25s
run helm history "$REL" -n "$NS" --max 3
pods

step "Checks"
verify "the broken upgrade failed (release status was 'failed')" test "$broken_rc" -ne 0
# Every changed line of the manifest diff must be a readiness "path:" line.
only_probe_changed() {
  local changed
  changed="$(grep '^[<>]' <<<"$rev_diff" || true)"
  [[ -n "$changed" ]] && ! grep -qv 'path: ' <<<"$changed"
}
verify "broken revision = stable revision + readiness probe path only" only_probe_changed
verify "the broken pod $broken_pod was never Ready" test "$broken_ready" != "True"
verify "during the failure the images stayed the stable ones" test "$during_images" = "$stable_images"
verify "during the failure users got the stable page ($stable_page)" \
  test -n "$stable_page" -a "$during_page" = "$stable_page"
verify "release status is deployed again" test "$(status_of)" = "deployed"
verify "live manifest is identical to stable revision $stable_rev" \
  cmp -s <(helm get manifest "$REL" -n "$NS" --revision "$stable_rev") <(helm get manifest "$REL" -n "$NS")
verify "backend readiness probe is back to /health" test "$(readiness_path)" = "/health"
# "rollout status" is complete only when every pod of the current version is
# Ready AND the pods of the broken version are gone.
verify "backend rollout complete (broken pod replaced by the stable one)" \
  kubectl rollout status deployment/gitops-galaxy-backend -n "$NS" --timeout=15s
verify "images and page are the stable ones again" \
  test "$(images)" = "$stable_images" -a "$(page_versions "$URL")" = "$stable_page"

finish
