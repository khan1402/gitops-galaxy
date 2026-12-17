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
#      external-secrets, database + app-dev + app-staging + app-prod,
#      jenkins + image-updater (last)
#   6. Wait for the Applications up to vault + external-secrets
#   7. Vault                          - scripts/vault-init.sh: initialize,
#      unseal, configure, write the database passwords. It must run HERE:
#      the Applications "database", "app-dev", "app-staging", "app-prod"
#      (next wave) get their database logins from Vault through ESO, and
#      their Cluster / Deployments are applied only after those Secrets
#      exist. If a first sync already gave up while Vault was not ready, one
#      new sync is requested.
#   8. Wait for the rest (database, app-dev, app-staging, app-prod, jenkins,
#      image-updater, root)
# Afterwards (once, needs an admin login to ArgoCD): scripts/create-ci-token.sh
# - the token of the ArgoCD user "ci" for the Jenkins pipeline. ArgoCD makes
# it, so it can only exist after ArgoCD runs; Jenkins starts without it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
APPS_BEFORE_VAULT=(cluster-base cnpg-operator vault external-secrets)   # in sync-wave order
APPS_AFTER_VAULT=(database app-dev app-staging app-prod jenkins image-updater root)   # root is Healthy only when all children are
TIMEOUT=900                                                             # seconds for steps 6-8 together

for tool in kubectl helm argocd curl jq openssl vault; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done
kubectl version --request-timeout=5s >/dev/null || { echo "ERROR: kubectl cannot reach the cluster"; exit 1; }

echo "==> 1/8 Namespaces, ResourceQuotas, LimitRanges"
kubectl apply -f manifests/namespaces/

echo "==> 2/8 ArgoCD"
bash scripts/install-argocd.sh

echo "==> 3/8 Secrets (from security/secrets/secrets.env)"
bash scripts/create-secrets.sh

echo "==> 4/8 AppProjects"
kubectl apply -f argocd/projects/

echo "==> 5/8 Root Application (app-of-apps)"
kubectl apply -f argocd/root-app.yaml

# wait_app <name>: until the Application is Synced/Healthy, or stop the script after TIMEOUT.
start=$SECONDS
wait_app() {
  local app="$1" state
  while :; do
    state="$(kubectl get application "$app" -n argocd \
               -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
    if [[ "$state" == "Synced/Healthy" ]]; then
      printf '    %-17s Synced/Healthy  (%d s)\n' "$app" $((SECONDS - start))
      return 0
    fi
    if (( SECONDS - start > TIMEOUT )); then
      echo "ERROR: $app is '${state:-not created yet}' after $TIMEOUT s. Look at:"
      echo "  kubectl get applications -n argocd"
      echo "  kubectl describe application $app -n argocd"
      exit 1
    fi
    sleep 5
  done
}

echo "==> 6/8 Waiting for the Applications up to Vault and ESO (max $((TIMEOUT / 60)) min in total)"
for app in "${APPS_BEFORE_VAULT[@]}"; do wait_app "$app"; done

echo "==> 7/8 Vault: initialize/unseal/configure, database passwords (scripts/vault-init.sh)"
bash scripts/vault-init.sh
# ArgoCD does not retry an automated sync that failed for the same Git
# revision. If one of the Applications that read Vault (through ESO) failed
# while Vault was not ready, request one new sync (the same "operation" field
# the argocd CLI sets).
for app in database app-dev app-staging app-prod; do
  phase="$(kubectl get application "$app" -n argocd -o jsonpath='{.status.operationState.phase}' 2>/dev/null || true)"
  if [[ "$phase" == "Failed" || "$phase" == "Error" ]]; then
    echo "    Application $app: last sync $phase (Vault was not ready yet) - requesting a new sync"
    kubectl patch application "$app" -n argocd --type merge \
      -p '{"operation":{"initiatedBy":{"username":"deploy-all.sh"},"sync":{}}}' >/dev/null
  fi
done

echo "==> 8/8 Waiting for the remaining Applications"
for app in "${APPS_AFTER_VAULT[@]}"; do wait_app "$app"; done

cat <<'EOF'

Everything is deployed and managed by ArgoCD.
  ArgoCD UI : http://argocd.192.168.0.122.nip.io/
  Jenkins   : http://jenkins.192.168.0.122.nip.io/
  App (dev) : http://app-dev.192.168.0.122.nip.io/
  App (stg) : http://app-staging.192.168.0.122.nip.io/
  App (prod): http://app-prod.192.168.0.122.nip.io/
Vault is initialized. Keep a second copy of security/secrets/vault-init.json.
After every VM boot: bash scripts/vault-unseal.sh
Next (once): the ArgoCD token for Jenkins
  argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin
  bash scripts/create-ci-token.sh
Checks    : bash scripts/validate.sh --live
EOF
