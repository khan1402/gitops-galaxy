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
#   1. install / reset the release to the base values
#      (scripts/demo/helm-demo-values.yaml: version 1.0.0)
#   2. upgrade with three example values files from charts/gitops-galaxy/ci/:
#        image-version-values.yaml  -> image tag 0.9.0
#        resources-values.yaml      -> higher CPU / memory limits
#        env-values.yaml            -> changed / new environment variables
#   3. print proof of each change from the LIVE objects (Deployment spec,
#      running pod, page served through the Ingress)
#
# Needs the images zeek14/galaxy-{backend,frontend}:{1.0.0,0.9.0} on Docker Hub.
# The very first run also downloads these images to the node; run it once
# before the review so the timed run stays under 60 s.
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

# jp <deployment> <jsonpath>: read one field of a live Deployment.
jp() { kubectl get -n "$NS" "$1" -o jsonpath="$2"; }
# live_pod <component>: the newest pod of a component that is not shutting
# down (right after a rollout an old pod can still be terminating).
live_pod() {
  kubectl get pods -n "$NS" -l app.kubernetes.io/instance="$REL",app.kubernetes.io/component="$1" \
    --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' \
    | awk 'NF == 1 {name = $1} END {print name}'
}
# envof <component> <variable>: the value INSIDE a running pod of the
# component (proves the pod really got it, not only the Deployment spec).
envof() { kubectl exec -n "$NS" "$(live_pod "$1")" -- printenv "$2" 2>/dev/null || echo "(not set)"; }
# page_versions: the version line of the page, served through the Ingress.
page_versions() { curl -s -m 5 "$URL" | grep -o 'Frontend [^<]*' | head -1 || true; }

# show_state: print the values this demo changes, read from the cluster.
show_state() {
  printf '  %-34s %s\n' \
    "backend image (Deployment)"    "$(jp $BE '{.spec.template.spec.containers[0].image}')" \
    "frontend image (Deployment)"   "$(jp $FE '{.spec.template.spec.containers[0].image}')" \
    "backend limits cpu / memory"   "$(jp $BE '{.spec.template.spec.containers[0].resources.limits.cpu} / {.spec.template.spec.containers[0].resources.limits.memory}')" \
    "frontend limits cpu / memory"  "$(jp $FE '{.spec.template.spec.containers[0].resources.limits.cpu} / {.spec.template.spec.containers[0].resources.limits.memory}')" \
    "APP_ENVIRONMENT (frontend pod)" "$(envof frontend APP_ENVIRONMENT)" \
    "DEMO_GREETING (frontend pod)"  "$(envof frontend DEMO_GREETING)" \
    "DEMO_LOG_LABEL (backend pod)"  "$(envof backend DEMO_LOG_LABEL)" \
    "page through the Ingress"      "$(page_versions)"
}

step "Install / reset the release to the base values (version 1.0.0)"
run helm upgrade --install "$REL" "$CHART" -n "$NS" -f "$BASE" \
  --reset-values --wait --timeout 50s
show_state

step "Upgrade with the example values files (image version, limits, env vars)"
run helm upgrade "$REL" "$CHART" -n "$NS" -f "$BASE" \
  -f "$CHART/ci/image-version-values.yaml" \
  -f "$CHART/ci/resources-values.yaml" \
  -f "$CHART/ci/env-values.yaml" \
  --wait --timeout 50s
show_state

step "Release history"
run helm history "$REL" -n "$NS" --max 4

step "Checks (live objects after the upgrade)"
verify "backend image is 0.9.0"  test "$(jp $BE '{.spec.template.spec.containers[0].image}')" = "zeek14/galaxy-backend:0.9.0"
verify "frontend image is 0.9.0" test "$(jp $FE '{.spec.template.spec.containers[0].image}')" = "zeek14/galaxy-frontend:0.9.0"
verify "the live backend pod runs 0.9.0" \
  test "$(kubectl get pod -n "$NS" "$(live_pod backend)" -o jsonpath='{.spec.containers[0].image}')" = "zeek14/galaxy-backend:0.9.0"
verify "backend limits 750m / 384Mi" \
  test "$(jp $BE '{.spec.template.spec.containers[0].resources.limits.cpu}/{.spec.template.spec.containers[0].resources.limits.memory}')" = "750m/384Mi"
verify "frontend limits 600m / 320Mi" \
  test "$(jp $FE '{.spec.template.spec.containers[0].resources.limits.cpu}/{.spec.template.spec.containers[0].resources.limits.memory}')" = "600m/320Mi"
verify "APP_ENVIRONMENT changed in the running frontend pod" test "$(envof frontend APP_ENVIRONMENT)" = "helm-demo-changed"
verify "DEMO_GREETING (ConfigMap) is in the running frontend pod" test "$(envof frontend DEMO_GREETING)" = "hello from ci/env-values.yaml"
verify "DEMO_LOG_LABEL is in the running backend pod" test "$(envof backend DEMO_LOG_LABEL)" = "changed-by-helm"
verify "the page shows version 0.9.0 for frontend and backend" grep -q "Frontend 0.9.0 · Backend 0.9.0" <<<"$(page_versions)"
verify "Helm release status is deployed" \
  test "$(helm status "$REL" -n "$NS" | awk '/^STATUS:/ {print $2}')" = "deployed"

finish
