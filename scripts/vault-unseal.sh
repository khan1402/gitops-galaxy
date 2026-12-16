#!/usr/bin/env bash
# vault-unseal.sh - unseal Vault after a restart (run after EVERY VM boot).
#
# Runs on the WSL laptop, with kubectl connected to the cluster:
#   bash scripts/vault-unseal.sh
#
# Why this is needed: Vault encrypts all its data. After every start (VM
# boot, pod restart) it is SEALED - it has the data but not the key to read
# it - until it gets the unseal key. The key is kept only on this laptop in
# security/secrets/vault-init.json (written by scripts/vault-init.sh,
# gitignored), never in Git or in the cluster.
#
# While Vault is sealed, the apps keep working with the Kubernetes Secrets
# the External Secrets Operator made earlier; only new or changed secrets
# cannot reach them until Vault is unsealed. The SecretStores and
# ExternalSecrets show "not ready" meanwhile, so the ArgoCD Application
# "database" is Degraded until this script has run.
#
# Steps: wait for the pod vault-0 (up to 3 min after a boot), port-forward,
# unseal (skipped if already unsealed), wait until Vault is active, print
# the status, ask ESO to read Vault again at once (eso_refresh). Safe to
# run at any time. Needs: kubectl, curl, jq (scripts/install-tools.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=vault-lib.sh
. "$ROOT/scripts/vault-lib.sh"

for tool in kubectl curl jq; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done

echo "==> Waiting for pod $VAULT_NAMESPACE/$VAULT_POD (max 3 min)"
# Ready = the server answers, also while sealed (vault/values.yaml, readinessProbe).
kubectl wait pod "$VAULT_POD" -n "$VAULT_NAMESPACE" --for=condition=Ready --timeout=180s >/dev/null

echo "==> Connecting (kubectl port-forward -> $VAULT_ADDR)"
vault_connect

status="$(vault_seal_status)"
if [[ "$(jq -r '.initialized' <<<"$status")" != "true" ]]; then
  echo "ERROR: Vault is not initialized yet - run scripts/vault-init.sh (once)"
  exit 1
fi

echo "==> Unsealing"
vault_unseal
vault_wait_active

status="$(vault_seal_status)"
echo "==> Vault: $(jq -r '"initialized=\(.initialized) sealed=\(.sealed) storage=\(.storage_type) version=\(.version)"' <<<"$status")"

# ESO paused its retries while Vault was sealed: make it read Vault now, so
# the ExternalSecrets (and the ArgoCD Application "database") are healthy
# again within seconds instead of minutes.
echo "==> External Secrets Operator: refresh now"
eso_refresh
echo "Done. Check everything with: bash scripts/demo/vault-status.sh"
