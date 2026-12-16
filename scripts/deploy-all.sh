#!/usr/bin/env bash
# deploy-all.sh - deploy the whole project onto the running cluster, in the right order.
#
# Runs on the WSL laptop, with kubectl, helm (v4) and the argocd CLI connected
# to the cluster, and security/secrets/secrets.env filled in:
#   bash scripts/deploy-all.sh
# The cluster itself must already exist (scripts/setup-cluster.sh on galaxy-vm);
# this script never rebuilds the VM or Minikube. Safe to run again: every step
# only creates what is missing or applies changes.
#
# Order and why:
#   1. Namespaces + quotas (kubectl)  - the Secrets in step 3 need the
#      namespaces; ArgoCD's "cluster-base" adopts these objects later
#   2. ArgoCD (Helm)                  - scripts/install-argocd.sh (bootstrap)
#   3. Secrets                        - scripts/create-secrets.sh: ArgoCD's Gitea
#      login must exist before ArgoCD reads the repo; Jenkins' Secrets before Jenkins
#   4. AppProjects (kubectl)          - the fences must exist before any
#      Application refers to them (the root app manages them afterwards)
#   5. Root Application (kubectl)     - from here on ArgoCD deploys everything
#      from Git, wave by wave: cluster-base, cnpg-operator + vault +
#      external-secrets, database + app-dev, jenkins + image-updater (last)
#   6. Wait until every Application is Synced and Healthy
# Afterwards (once, needs an admin login to ArgoCD): scripts/create-ci-token.sh
# - the token of the ArgoCD user "ci" for the Jenkins pipeline. ArgoCD makes
# it, so it can only exist after ArgoCD runs; Jenkins starts without it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
APPS=(cluster-base cnpg-operator vault external-secrets database app-dev jenkins image-updater)   # in sync-wave order
TIMEOUT=900                                                    # seconds for step 6

for tool in kubectl helm argocd; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done
kubectl version --request-timeout=5s >/dev/null || { echo "ERROR: kubectl cannot reach the cluster"; exit 1; }

echo "==> 1/6 Namespaces, ResourceQuotas, LimitRanges"
kubectl apply -f manifests/namespaces/

echo "==> 2/6 ArgoCD"
bash scripts/install-argocd.sh

echo "==> 3/6 Secrets (from security/secrets/secrets.env)"
bash scripts/create-secrets.sh

echo "==> 4/6 AppProjects"
kubectl apply -f argocd/projects/

echo "==> 5/6 Root Application (app-of-apps)"
kubectl apply -f argocd/root-app.yaml

echo "==> 6/6 Waiting for the Applications (max $((TIMEOUT / 60)) min)"
start=$SECONDS
for app in "${APPS[@]}" root; do   # root is Healthy only when all children are
  while :; do
    state="$(kubectl get application "$app" -n argocd \
               -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
    if [[ "$state" == "Synced/Healthy" ]]; then
      printf '    %-17s Synced/Healthy  (%d s)\n' "$app" $((SECONDS - start))
      break
    fi
    if (( SECONDS - start > TIMEOUT )); then
      echo "ERROR: $app is '${state:-not created yet}' after $TIMEOUT s. Look at:"
      echo "  kubectl get applications -n argocd"
      echo "  kubectl describe application $app -n argocd"
      exit 1
    fi
    sleep 5
  done
done

cat <<'EOF'

Everything is deployed and managed by ArgoCD.
  ArgoCD UI : http://argocd.192.168.0.122.nip.io/
  Jenkins   : http://jenkins.192.168.0.122.nip.io/
  App (dev) : http://app-dev.192.168.0.122.nip.io/
Next (once): Vault - initialize, unseal, configure, load the first secrets
  bash scripts/vault-init.sh          (after every VM boot: bash scripts/vault-unseal.sh)
Next (once): the ArgoCD token for Jenkins
  argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin
  bash scripts/create-ci-token.sh
Checks    : bash scripts/validate.sh --live
EOF
