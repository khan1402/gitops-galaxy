#!/usr/bin/env bash
# vault-init.sh - initialize, unseal and configure Vault, and load its first secrets.
#
# Runs on the WSL laptop, with kubectl connected to the cluster, after the
# ArgoCD Application "vault" is Synced/Healthy:
#   bash scripts/vault-init.sh
#
# Safe to run again at any time: every step checks first and only does what
# is missing; policies and roles are written again from Git (so a changed
# policy file is applied by running the script again). Existing secret
# values are NEVER changed.
#
# Steps:
#   1. Initialize (only the first time): Vault creates its encryption key,
#      split into 1 "unseal key" (1 share, threshold 1 - one operator), and a
#      root token. Both go straight into security/secrets/vault-init.json
#      (mode 600, gitignored) on this laptop and are never printed. Keep a
#      second copy (e.g. in a password manager): without the file Vault can
#      never be unsealed again (all its data lost).
#   2. Unseal (if sealed) and wait until Vault is active.
#   3. Secrets engine "kv" version 2 at the path secret/ (stores key/value
#      secrets with a version history).
#   4. Kubernetes auth method: a pod's ServiceAccount token is the login.
#      Vault checks every token with the Kubernetes API (TokenReview), using
#      its own ServiceAccount token and CA (it runs in the cluster) and the
#      "system:auth-delegator" right from its Helm chart.
#   5. Policies from Git: every vault/policies/<name>.hcl becomes the policy
#      <name>.
#   6. One Kubernetes auth role per policy, same name. Role <name> accepts ONLY
#      the ServiceAccount "eso-vault" in the namespace <name>, ONLY tokens made
#      for the audience "vault", and gives ONLY the policy <name> (+ Vault's
#      built-in "default" policy: a token may look up / renew / revoke
#      itself). Vault tokens from this login live 15 min.
#        app-dev, app-staging, app-prod  - the app namespaces (step 5d)
#        database                        - the CloudNativePG namespace (step 5c)
#   7. First data: the database login of each environment at
#      secret/gitops-galaxy/<env>/database (username, password, dbname, host,
#      port). If it is already in Vault it is kept. Otherwise the password
#      PostgreSQL already uses is IMPORTED from the first Kubernetes Secret
#      found, so nothing changes for PostgreSQL:
#        database/galaxy-db-role-app-<env>  made by ESO from Vault (exists if
#                                           Vault was rebuilt but the cluster
#                                           was not)
#        database/galaxy-db-app             dev, before step 5c (made by the
#                                           operator)
#        database/galaxy-db-app-<env>       staging/prod, before step 5c (made
#                                           by the old create-secrets.sh)
#      Fresh install (no Secret at all): a new random password. Values travel
#      Kubernetes Secret -> pipe -> "vault kv put ... password=-" (stdin):
#      never on a command line, never printed.
#   8. Ask the External Secrets Operator to read Vault now (eso_refresh in
#      scripts/vault-lib.sh): the ESO Secrets appear within seconds.
#
# The root token is used only by these scripts and the demos, read from the
# file. Needs: kubectl, curl, jq, openssl, vault CLI (scripts/install-tools.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=vault-lib.sh
. "$ROOT/scripts/vault-lib.sh"

POLICY_DIR=vault/policies
ROLE_SERVICE_ACCOUNT=eso-vault        # the same name in every namespace
ROLE_AUDIENCE=vault                   # tokens must be made for Vault, not for the Kubernetes API
ROLE_TOKEN_TTL=15m
ENVIRONMENTS=(dev staging prod)
DB_HOST=galaxy-db-rw.database.svc     # CloudNativePG read-write Service of the cluster galaxy-db
DB_PORT=5432

for tool in kubectl curl jq openssl vault; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done

echo "==> Connecting (kubectl port-forward -> $VAULT_ADDR)"
vault_connect

# --- 1. Initialize -----------------------------------------------------------------
echo "==> 1/8 Initialize"
if [[ "$(vault_seal_status | jq -r '.initialized')" == "true" ]]; then
  [[ -f "$VAULT_INIT_FILE" ]] || {
    echo "ERROR: Vault is initialized, but $VAULT_INIT_FILE is missing."
    echo "       Without its unseal key and root token this Vault cannot be used."
    echo "       Restore the file from your backup."
    exit 1
  }
  echo "    already initialized - kept ($VAULT_INIT_FILE)"
else
  if [[ -e "$VAULT_INIT_FILE" ]]; then
    echo "ERROR: Vault is NOT initialized, but $VAULT_INIT_FILE exists."
    echo "       It belongs to an older Vault (e.g. its volume was deleted). Move it"
    echo "       away (keep a copy), then run this script again."
    exit 1
  fi
  mkdir -p "$(dirname "$VAULT_INIT_FILE")"
  # umask 077: the file is created readable only by you, before anything is in it.
  ( umask 077
    curl -sf -m 30 -X PUT --data '{"secret_shares": 1, "secret_threshold": 1}' \
      "$VAULT_ADDR/v1/sys/init" > "$VAULT_INIT_FILE.tmp" )
  jq -e '.root_token and (.keys_base64 | length == 1)' "$VAULT_INIT_FILE.tmp" >/dev/null \
    || { rm -f "$VAULT_INIT_FILE.tmp"; echo "ERROR: unexpected answer from Vault's init"; exit 1; }
  mv "$VAULT_INIT_FILE.tmp" "$VAULT_INIT_FILE"
  chmod 600 "$VAULT_INIT_FILE"
  echo "    initialized: unseal key + root token saved to $VAULT_INIT_FILE (mode 600)"
  echo "    Keep a second copy of this file (e.g. password manager) - without it Vault cannot be unsealed."
fi

# --- 2. Unseal -----------------------------------------------------------------------
echo "==> 2/8 Unseal"
vault_unseal
vault_wait_active
vault_use_root_token

# --- 3. KV version 2 at secret/ ---------------------------------------------------------
echo "==> 3/8 Secrets engine kv-v2 at secret/"
engines="$(vault secrets list -format=json)"
if jq -e 'has("secret/")' <<<"$engines" >/dev/null; then
  [[ "$(jq -r '."secret/".options.version' <<<"$engines")" == "2" ]] \
    || { echo "ERROR: secret/ exists but is not kv version 2"; exit 1; }
  echo "    already enabled - kept"
else
  vault secrets enable -path=secret -version=2 \
    -description="gitops-galaxy secrets (read by the External Secrets Operator)" kv
fi

# --- 4. Kubernetes auth -------------------------------------------------------------------
echo "==> 4/8 Auth method kubernetes"
if vault auth list -format=json | jq -e 'has("kubernetes/")' >/dev/null; then
  echo "    already enabled - kept"
else
  vault auth enable -description="ServiceAccount tokens of this cluster" kubernetes
fi
# Only the API address is set: inside the cluster Vault uses its own
# ServiceAccount token and the cluster CA for the TokenReview calls (the
# plugin's default "local CA and JWT").
# VAULT_TEST_OUTSIDE_CLUSTER=1 is set ONLY by validate.sh's offline test, where
# Vault runs on the laptop without a ServiceAccount to read the CA from.
k8s_config=(kubernetes_host="https://kubernetes.default.svc:443")
[[ "${VAULT_TEST_OUTSIDE_CLUSTER:-}" == "1" ]] && k8s_config+=(disable_local_ca_jwt=true)
vault write auth/kubernetes/config "${k8s_config[@]}" >/dev/null
echo "    config: kubernetes_host=https://kubernetes.default.svc:443 (Vault's own ServiceAccount does the TokenReview)"

# --- 5. Policies from Git -------------------------------------------------------------------
echo "==> 5/8 Policies from $POLICY_DIR/"
policies=()
for file in "$POLICY_DIR"/*.hcl; do
  name="$(basename "$file" .hcl)"
  policies+=("$name")
  vault policy write "$name" "$file" >/dev/null
  echo "    $name  <- $file"
done

# --- 6. Kubernetes auth roles ------------------------------------------------------------------
echo "==> 6/8 Kubernetes auth roles (one per policy)"
for name in "${policies[@]}"; do
  vault write "auth/kubernetes/role/$name" \
    bound_service_account_names="$ROLE_SERVICE_ACCOUNT" \
    bound_service_account_namespaces="$name" \
    audience="$ROLE_AUDIENCE" \
    token_policies="$name" \
    token_ttl="$ROLE_TOKEN_TTL" \
    token_max_ttl="$ROLE_TOKEN_TTL" >/dev/null
  echo "    $name: ServiceAccount $name/$ROLE_SERVICE_ACCOUNT, audience $ROLE_AUDIENCE -> policy $name (token $ROLE_TOKEN_TTL)"
done

# --- 7. First data: database logins -------------------------------------------------------------
echo "==> 7/8 Database logins at secret/gitops-galaxy/<env>/database"
for env in "${ENVIRONMENTS[@]}"; do
  path="gitops-galaxy/$env/database"
  if vault kv get -mount=secret "$path" >/dev/null 2>&1; then
    echo "    $env: already in Vault - kept (value unchanged)"
    continue
  fi
  # Candidates, newest name first (see the header, step 7).
  candidates=("galaxy-db-role-app-$env")
  if [[ "$env" == "dev" ]]; then candidates+=(galaxy-db-app); else candidates+=("galaxy-db-app-$env"); fi
  password=""
  for k8s_secret in "${candidates[@]}"; do
    password="$(kubectl get secret "$k8s_secret" -n database -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
    [[ -n "$password" ]] && break
  done
  if [[ -n "$password" ]]; then
    source_text="imported from the Secret database/$k8s_secret (PostgreSQL keeps its password)"
  else
    password="$(openssl rand -hex 24)"
    source_text="new random password (none of these Secrets found: ${candidates[*]})"
  fi
  printf '%s' "$password" | vault kv put -mount=secret "$path" \
    username="app_$env" dbname="app_$env" host="$DB_HOST" port="$DB_PORT" password=- >/dev/null
  unset password
  echo "    $env: written - $source_text"
done

# --- 8. ESO: read Vault now ----------------------------------------------------------------------
# On a fresh install the SecretStores already tried (and failed) before
# Vault was configured; this makes them try again at once.
echo "==> 8/8 External Secrets Operator: read Vault now"
eso_refresh

cat <<EOF

Vault is initialized, unsealed and configured.
  Status (read-only, no values shown): bash scripts/demo/vault-status.sh
  After every VM boot:                 bash scripts/vault-unseal.sh
  Unseal key + root token:             $VAULT_INIT_FILE  (keep a second copy)
EOF
