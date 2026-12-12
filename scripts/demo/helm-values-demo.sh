#!/usr/bin/env bash
# helm-values-demo.sh - review demo: the chart is customised through values files.
#
# Runs on the WSL laptop (helm + kubectl connected to the cluster):
#   bash scripts/demo/helm-values-demo.sh
#
# Namespace "helm-demo", release "gitops-galaxy", plain helm CLI - NOT ArgoCD.
# Why: ArgoCD renders a chart with "helm template" and applies the result
# itself. It never creates a Helm release, so with ArgoCD there is no
# "helm upgrade", "helm history", "helm rollback" or "helm test" to show.
# These Helm demos therefore use their own namespace that ArgoCD does not
# deploy into (ArgoCD manages only the namespace object and its quota).
#
# Steps:
#   1. bring the release to the base values (scripts/demo/helm-demo-values.yaml:
#      version 1.0.0) - skipped when the live objects already match them
#   2. upgrade with three example values files from charts/gitops-galaxy/ci/:
#        image-version-values.yaml  -> image tag 0.9.0
#        resources-values.yaml      -> higher CPU / memory limits
#        env-values.yaml            -> changed / new environment variables
#   3. print proof of each change from the LIVE objects (Deployment spec,
#      running pod, page served through the Ingress)
#
# Needs the images zeek14/galaxy-{backend,frontend}:{1.0.0,0.9.0} on Docker Hub.
# The very first run also downloads these images to the node; run it once
# before the review so the timed run stays under 60 s. Usually 30-45 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need helm kubectl curl

NS=helm-demo
REL=gitops-galaxy
BASE="$ROOT/scripts/demo/helm-demo-values.yaml"
URL="http://helm-demo.192.168.0.122.nip.io/"
BE=deployment/gitops-galaxy-backend
FE=deployment/gitops-galaxy-frontend
C0='.spec.template.spec.containers[0]'

# jp <deployment> <jsonpath>: read one field of a live Deployment.
jp() { kubectl get -n "$NS" "$1" -o jsonpath="$2" 2>/dev/null || true; }
# envof <component> <variable>: the value INSIDE the newest running pod of
# the component (proves the pod really got it, not only the Deployment spec).
envof() {
  local pod
  pod="$(newest_pod "$NS" "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=$1")"
  kubectl exec -n "$NS" "$pod" -- printenv "$2" 2>/dev/null || echo "(not set)"
}

# read_state: read every value this demo changes ONCE from the cluster.
read_state() {
  S_STATUS="$(helm status "$REL" -n "$NS" 2>/dev/null | awk '/^STATUS:/ {print $2}' || true)"
  S_BE_IMAGE="$(jp $BE "{$C0.image}")"
  S_FE_IMAGE="$(jp $FE "{$C0.image}")"
  S_BE_LIMITS="$(jp $BE "{$C0.resources.limits.cpu}/{$C0.resources.limits.memory}")"
  S_FE_LIMITS="$(jp $FE "{$C0.resources.limits.cpu}/{$C0.resources.limits.memory}")"
  S_APP_ENV="$(envof frontend APP_ENVIRONMENT)"
  S_GREETING="$(envof frontend DEMO_GREETING)"
  S_LOG_LABEL="$(envof backend DEMO_LOG_LABEL)"
  S_PAGE="$(page_versions "$URL")"
}

show_state() {
  printf '  %-32s %s\n' \
    "release status"                 "${S_STATUS:-none}" \
    "backend image (Deployment)"     "$S_BE_IMAGE" \
    "frontend image (Deployment)"    "$S_FE_IMAGE" \
    "backend limits cpu/memory"      "$S_BE_LIMITS" \
    "frontend limits cpu/memory"     "$S_FE_LIMITS" \
    "APP_ENVIRONMENT (frontend pod)" "$S_APP_ENV" \
    "DEMO_GREETING (frontend pod)"   "$S_GREETING" \
    "DEMO_LOG_LABEL (backend pod)"   "$S_LOG_LABEL" \
    "page through the Ingress"       "$S_PAGE"
}

# at_base: true when the live objects show exactly the base values.
at_base() {
  [[ "$S_STATUS" == "deployed" &&
     "$S_BE_IMAGE" == "zeek14/galaxy-backend:1.0.0" && "$S_FE_IMAGE" == "zeek14/galaxy-frontend:1.0.0" &&
     "$S_BE_LIMITS" == "500m/256Mi" && "$S_FE_LIMITS" == "500m/256Mi" &&
     "$S_APP_ENV" == "helm-demo" && "$S_GREETING" == "(not set)" && "$S_LOG_LABEL" == "(not set)" ]]
}

step "Base values (version 1.0.0, default limits, no demo variables)"
read_state
if at_base; then
  echo "the release already runs the base values - reset skipped"
else
  run helm upgrade --install "$REL" "$CHART" -n "$NS" -f "$BASE" \
    --reset-values --wait --timeout 40s
  read_state
fi
show_state

step "Upgrade with the example values files (image version, limits, env vars)"
run helm upgrade "$REL" "$CHART" -n "$NS" -f "$BASE" \
  -f "$CHART/ci/image-version-values.yaml" \
  -f "$CHART/ci/resources-values.yaml" \
  -f "$CHART/ci/env-values.yaml" \
  --wait --timeout 40s
read_state
show_state

step "Release history"
run helm history "$REL" -n "$NS" --max 3

step "Checks (live objects after the upgrade)"
verify "Helm release status is deployed"  test "$S_STATUS" = "deployed"
verify "backend image is 0.9.0"           test "$S_BE_IMAGE" = "zeek14/galaxy-backend:0.9.0"
verify "frontend image is 0.9.0"          test "$S_FE_IMAGE" = "zeek14/galaxy-frontend:0.9.0"
verify "the newest running backend pod uses 0.9.0" \
  test "$(kubectl get pod -n "$NS" "$(newest_pod "$NS" "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=backend")" \
          -o jsonpath='{.spec.containers[0].image}')" = "zeek14/galaxy-backend:0.9.0"
verify "backend limits 750m / 384Mi"      test "$S_BE_LIMITS" = "750m/384Mi"
verify "frontend limits 600m / 320Mi"     test "$S_FE_LIMITS" = "600m/320Mi"
verify "APP_ENVIRONMENT changed in the running frontend pod"     test "$S_APP_ENV" = "helm-demo-changed"
verify "DEMO_GREETING (ConfigMap) is in the running frontend pod" test "$S_GREETING" = "hello from ci/env-values.yaml"
verify "DEMO_LOG_LABEL is in the running backend pod"            test "$S_LOG_LABEL" = "changed-by-helm"
verify "the page shows version 0.9.0 for frontend and backend"   test "$S_PAGE" = "Frontend 0.9.0 · Backend 0.9.0"

finish
