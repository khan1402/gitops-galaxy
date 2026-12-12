#!/usr/bin/env bash
# helm-test.sh - review demo: test the deployed chart with "helm test".
#
# Runs on the WSL laptop (helm + kubectl connected to the cluster):
#   bash scripts/demo/helm-test.sh
#
# Namespace "helm-demo", release "gitops-galaxy", plain helm CLI - NOT ArgoCD.
# Why: "helm test" needs a Helm release. ArgoCD renders the chart with
# "helm template" and creates no release; it also ignores "helm.sh/hook: test"
# resources, so under ArgoCD the test pod is never created.
#
# "helm test" creates the chart's test pod (templates/tests/test-health.yaml),
# which calls /health on the backend and the frontend Service, waits until the
# pod finishes and reports Succeeded / Failed. --logs prints the pod's output.
# Usually done in 10-20 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need helm kubectl

NS=helm-demo
REL=gitops-galaxy
BASE="$ROOT/scripts/demo/helm-demo-values.yaml"

step "Release to test"
if [[ "$(helm status "$REL" -n "$NS" 2>/dev/null | awk '/^STATUS:/ {print $2}')" != "deployed" ]]; then
  echo "no deployed release yet - installing the base values first"
  run helm upgrade --install "$REL" "$CHART" -n "$NS" -f "$BASE" --reset-values --wait --timeout 40s
fi
run helm status "$REL" -n "$NS"

step "helm test"
out_file="$(mktemp)"
trap 'rm -f "$out_file"' EXIT
printf '%s$ helm test %s -n %s --logs --timeout 40s%s\n' "$C_DIM" "$REL" "$NS" "$C_OFF"
test_rc=0
helm test "$REL" -n "$NS" --logs --timeout 40s 2>&1 | tee "$out_file" || test_rc=$?

step "Checks"
check "$test_rc" "helm test exit code $test_rc"
verify "test phase reported as Succeeded" grep -q "Phase:.*Succeeded" "$out_file"
verify "backend /health answered ok"  grep -q "PASS  http://gitops-galaxy-backend" "$out_file"
verify "frontend /health answered ok" grep -q "PASS  http://gitops-galaxy-frontend" "$out_file"

finish
