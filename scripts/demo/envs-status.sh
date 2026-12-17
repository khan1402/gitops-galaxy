#!/usr/bin/env bash
# envs-status.sh - review demo: dev, staging and prod run from one chart, each with ITS OWN database login from Vault.
#
# Runs on the WSL laptop (kubectl, curl, jq and the vault CLI; kubectl
# connected to the cluster), read-only:
#   bash scripts/demo/envs-status.sh
# Vault must be unsealed (after a VM boot: bash scripts/vault-unseal.sh).
# No root token is needed: Vault is asked with the namespaces' own identities.
#
# Per environment (dev, staging, prod = namespaces app-dev, app-staging, app-prod):
#   1. ArgoCD Application app-<env> Synced/Healthy
#   2. Version: the image tags of the backend and frontend Deployments, and
#      what the page shows through the Ingress app-<env>.192.168.0.122.nip.io
#   3. ESO: SecretStore "vault" Ready, ExternalSecret SecretSynced
#   4. The backend's database login (the app itself never opens a database
#      connection - it has no database code; this proves what a client in
#      the backend pod would get):
#        - inside the backend pod: PGUSER / PGDATABASE are app_<env>, the
#          database Service answers on PGHOST:PGPORT (TCP), and the password
#          FILE is the same as in the namespace's Secret (compared as SHA-256
#          hashes, which are never printed)
#        - that login works for its own database (psql over TCP inside the
#          PostgreSQL pod, password piped from the Secret via stdin)
#   5. Vault isolation: a real token of ServiceAccount app-<env>/eso-vault
#      (audience vault) logs in with role app-<env>, reads its own path, and
#      is refused another environment's path - Vault's own answer
#
# Passwords and tokens: never printed, never on a command line, never in a
# file. Finishes in about 20 s.
# Every lookup that fails (missing object, sealed Vault, no cluster) is
# recorded as a FAIL and the demo goes on to its summary.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=../vault-lib.sh
. "$ROOT/scripts/vault-lib.sh"
need kubectl curl jq vault

ENVIRONMENTS=(dev staging prod)
DB_NS=database
DB_CLUSTER=galaxy-db
# other_env <env>: the environment whose Vault path <env> must NOT read.
other_env() { case "$1" in dev) echo prod ;; staging) echo prod ;; prod) echo staging ;; esac; }

primary="$(kubectl get cluster "$DB_CLUSTER" -n "$DB_NS" -o jsonpath='{.status.currentPrimary}' 2>/dev/null || true)"

# login_own_db <namespace> <secret> <database>: psql over TCP inside the
# PostgreSQL pod with the username/password of the Secret. The password
# travels only through the pipe (stdin of kubectl exec).
login_own_db() {
  local user
  user="$(kubectl get secret "$2" -n "$1" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)" \
    || { echo "Secret $1/$2 not found"; return 1; }
  [[ -n "$primary" ]] || { echo "PostgreSQL cluster $DB_NS/$DB_CLUSTER not found"; return 1; }
  kubectl get secret "$2" -n "$1" -o jsonpath='{.data.password}' | base64 -d \
    | kubectl exec -i -n "$DB_NS" "$primary" -c postgres -- bash -c '
        IFS= read -r PGPASSWORD || true
        export PGPASSWORD
        exec psql "host=127.0.0.1 port=5432 sslmode=require connect_timeout=5 user=$1 dbname=$2" \
          -X -q -t -A -c "SELECT current_user || chr(64) || current_database()"
      ' login "$user" "$3" 2>&1
}

# In the backend pod: "<PGUSER> <PGDATABASE> <reachable|unreachable> <sha256 of the password file>".
# shellcheck disable=SC2016  # Python code, no shell expansion wanted
POD_CHECK='
import hashlib, os, socket
path = os.environ.get("DATABASE_PASSWORD_FILE", "")
digest = hashlib.sha256(open(path, "rb").read()).hexdigest() if path and os.path.isfile(path) else "-"
try:
    socket.create_connection((os.environ["PGHOST"], int(os.environ["PGPORT"])), 3).close()
    tcp = "reachable"
except Exception:
    tcp = "unreachable"
print(os.environ.get("PGUSER", "-"), os.environ.get("PGDATABASE", "-"), tcp, digest)
'

echo "==> Connecting to Vault (kubectl port-forward -> $VAULT_ADDR)"
vault_ok=true
if ! vault_connect; then
  vault_ok=false
  check 1 "Vault reachable through kubectl port-forward (the isolation steps below are skipped)"
fi

for env in "${ENVIRONMENTS[@]}"; do
  ns="app-$env"
  app="app-$env"
  secret="gitops-galaxy-db-$env"

  step "$env: Application $app (namespace $ns)"
  state="$(kubectl get application "$app" -n argocd -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
  verify "Application $app is Synced/Healthy (is: ${state:-missing})" test "$state" = "Synced/Healthy"
  be_image="$(kubectl get deployment gitops-galaxy-backend -n "$ns" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  fe_image="$(kubectl get deployment gitops-galaxy-frontend -n "$ns" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  be_tag="${be_image##*:}"; fe_tag="${fe_image##*:}"
  echo "    images: ${be_image:-none}  ${fe_image:-none}"
  page="$(page_versions "http://$ns.192.168.0.122.nip.io/")"
  echo "    page  : ${page:-no answer}"
  verify "$env: backend and frontend run the same version ($be_tag / $fe_tag)" test -n "$be_tag" -a "$be_tag" = "$fe_tag"
  verify "$env: the page through the Ingress shows version $be_tag for both" \
    grep -q "Frontend $fe_tag.*Backend $be_tag" <<<"$page"

  step "$env: database login from Vault (External Secrets Operator)"
  ready="$(kubectl get secretstore vault -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  verify "SecretStore $ns/vault Ready (Vault role $app)" test "$ready" = "True"
  es="$(kubectl get externalsecret "$secret" -n "$ns" -o json 2>/dev/null || echo '{}')"
  es_state="$(jq -r '[.status.conditions[]? | select(.type == "Ready") | "\(.status)/\(.reason)"] | first // "missing"' <<<"$es")"
  es_path="$(jq -r '[.spec.data[]?.remoteRef.key] | unique | join(",")' <<<"$es")"
  echo "    ExternalSecret $secret reads: ${es_path:-nothing}"
  verify "ExternalSecret $secret: Ready/SecretSynced (is: $es_state), reads only gitops-galaxy/$env/database" \
    test "$es_state/$es_path" = "True/SecretSynced/gitops-galaxy/$env/database"

  step "$env: the backend's login (values never shown)"
  pod_out="$(kubectl exec -n "$ns" deploy/gitops-galaxy-backend -c backend -- python -c "$POD_CHECK" 2>/dev/null || true)"
  read -r pg_user pg_db tcp pod_digest <<<"${pod_out:-- - - -}"
  # pipefail: a missing Secret makes the whole pipeline fail -> "missing".
  secret_digest="$(kubectl get secret "$secret" -n "$ns" -o jsonpath='{.data.password}' 2>/dev/null \
                   | base64 -d | sha256sum | cut -d' ' -f1)" || secret_digest=missing
  echo "    backend pod: PGUSER=$pg_user PGDATABASE=$pg_db, database Service $tcp"
  verify "$env backend: PGUSER and PGDATABASE are app_$env" test "$pg_user/$pg_db" = "app_$env/app_$env"
  verify "$env backend: the database Service answers (TCP)" test "$tcp" = "reachable"
  verify "$env backend: password file in the pod = password in Secret $ns/$secret (hashes compared, not shown)" \
    test "$pod_digest" != "-" -a "$pod_digest" = "$secret_digest"
  out="$(login_own_db "$ns" "$secret" "app_$env" || true)"
  echo "    login with $ns/$secret: ${out##*FATAL:  }"
  verify "$env: this login works for its own database app_$env" test "$out" = "app_$env@app_$env"

  step "$env: Vault isolation (ServiceAccount $ns/eso-vault, role $app)"
  if [[ "$vault_ok" != true ]]; then
    check 1 "$env: Vault isolation not checked - Vault not reachable"
    continue
  fi
  other="$(other_env "$env")"
  jwt="$(kubectl create token eso-vault -n "$ns" --audience vault --duration 10m 2>/dev/null || true)"
  answer="$(printf '%s' "$jwt" | vault write -format=json auth/kubernetes/login role="$app" jwt=- 2>&1 || true)"
  unset jwt
  token="$(jq -r '.auth.client_token // empty' <<<"$answer" 2>/dev/null || true)"
  if [[ -z "$token" ]]; then
    tail -2 <<<"$answer"
    check 1 "$ns/eso-vault logs in with Vault role $app"
    continue
  fi
  policies="$(jq -r '.auth.policies | sort | join(",")' <<<"$answer")"
  verify "$ns/eso-vault logs in with role $app; policies: $policies" test "$policies" = "$app,default"
  keys="$(VAULT_TOKEN="$token" vault kv get -format=json -mount=secret "gitops-galaxy/$env/database" 2>/dev/null \
          | jq -r '.data.data | keys | join(",")' || true)"
  verify "with it: read its own secret/gitops-galaxy/$env/database (keys: ${keys:-none})" \
    test "$keys" = "dbname,host,password,port,username"
  denied="$(VAULT_TOKEN="$token" vault kv get -mount=secret "gitops-galaxy/$other/database" 2>&1 || true)"
  echo "    Vault on gitops-galaxy/$other/database: $(grep -o 'Code: [0-9]*' <<<"$denied" | head -1) $(grep -o 'permission denied' <<<"$denied" | head -1)"
  verify "with it: secret/gitops-galaxy/$other/database is REFUSED (403 permission denied)" grep -q "permission denied" <<<"$denied"
  VAULT_TOKEN="$token" vault token revoke -self >/dev/null 2>&1 || true
  unset token
done

finish
