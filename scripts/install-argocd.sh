#!/usr/bin/env bash
# install-argocd.sh - install or upgrade ArgoCD with Helm (the GitOps bootstrap).
#
# Runs on the WSL laptop, with kubectl and helm (v4) connected to the cluster:
#   bash scripts/install-argocd.sh
# Called by scripts/deploy-all.sh. Safe to run again: "helm upgrade --install"
# installs the first time and later only applies changed values.
#
# What it does:
#   1. creates the "argocd" namespace with its quota (argocd/install/namespace.yaml)
#   2. installs the official argo-cd chart, pinned, with argocd/install/values.yaml
#   3. waits until every ArgoCD component is ready
#
# Why ArgoCD does not manage itself in this project:
#   - Bootstrap: something has to install ArgoCD before ArgoCD exists. That
#     first step is this script, whatever happens afterwards.
#   - Recovery: if ArgoCD synced its own installation and a bad commit broke
#     it (wrong values, broken image), the broken ArgoCD could not sync the fix.
#     Repair would need manual Helm/kubectl work anyway. Keeping the install in
#     plain Helm makes that the normal, documented path.
#   - Safety: the "argocd" namespace and ArgoCD's own objects are never inside
#     an Application, so no prune, self-heal or deleted Application can ever
#     delete ArgoCD (or the namespace with all its Applications).
# Upgrading ArgoCD = change CHART_VERSION / values.yaml, run this script again.
# Everything ELSE in the cluster is managed by ArgoCD (argocd/root-app.yaml).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAMESPACE=argocd
RELEASE=argocd
CHART_REPO=https://argoproj.github.io/argo-helm
CHART=argo-cd
CHART_VERSION=10.20.9          # ArgoCD v3.6.6 - pinned, latest stable in the argo-helm index on 2026-12-12
UI_HOST=argocd.192.168.0.122.nip.io

for tool in kubectl helm; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done
# Helm 4 is needed: "--wait" below uses Helm 4's watcher strategy.
helm_version="$(helm version --template '{{.Version}}')"
[[ "$helm_version" == v4.* ]] \
  || { echo "ERROR: Helm v4 needed, found $helm_version - check PATH (scripts/install-tools.sh)"; exit 1; }

echo "==> 1/3 Namespace '$NAMESPACE' with ResourceQuota and LimitRange"
kubectl apply -f "$ROOT/argocd/install/namespace.yaml"

echo "==> 2/3 Helm chart $CHART $CHART_VERSION (release '$RELEASE')"
# --repo: the chart is pulled straight from the official repository, so no
#         "helm repo add" state is needed on the laptop.
# --wait: Helm waits until all Deployments/StatefulSets are ready, so the
#         script only reports success when ArgoCD really runs.
helm upgrade --install "$RELEASE" "$CHART" \
  --repo "$CHART_REPO" \
  --version "$CHART_VERSION" \
  --namespace "$NAMESPACE" \
  --values "$ROOT/argocd/install/values.yaml" \
  --wait --timeout 5m

echo "==> 3/3 ArgoCD components"
kubectl get deployments,statefulsets -n "$NAMESPACE"
kubectl wait deployment --all -n "$NAMESPACE" --for=condition=Available --timeout=60s
kubectl rollout status statefulset/argocd-application-controller -n "$NAMESPACE" --timeout=60s

cat <<EOF

ArgoCD is installed.
  UI : http://$UI_HOST/   (Ingress from the Application "cluster-base";
       until it exists: kubectl -n $NAMESPACE port-forward svc/argocd-server 8080:80)

Initial admin password (only needed for the first setup; it is NOT printed here):
  argocd admin initial-password -n $NAMESPACE
CLI login:
  argocd login $UI_HOST:80 --grpc-web --plaintext --username admin

Next: bash scripts/create-secrets.sh   (repository login + developer password)
EOF
