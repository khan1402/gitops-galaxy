#!/usr/bin/env bash
# db-secrets.sh - review demo: the database passwords come from Vault, and each
# environment's role can reach ONLY its own database.
#
# Runs on the WSL laptop (kubectl and jq, connected to the cluster), read-only:
#   bash scripts/demo/db-secrets.sh
# Vault must be unsealed (after a VM boot: bash scripts/vault-unseal.sh).
#
# Checks, in order:
#   1. SecretStore database/vault is Ready (ESO logged in to Vault as
#      ServiceAccount eso-vault, Vault role "database")
#   2. each ExternalSecret galaxy-db-role-app-<env> is Ready (reason
#      SecretSynced), and its Secret is type basic-auth, owned by the
#      ExternalSecret, labelled cnpg.io/reload=true, with username + password
#   3. the CloudNativePG Cluster reports the managed roles app_dev,
#      app_staging, app_prod as "reconciled", none in "cannotReconcile", and
#      the password of each role was set from the CURRENT Secret version;
#      the roles have login and no admin rights (pg_roles)
#   4. pg_hba as PostgreSQL loaded it (pg_hba_file_rules): no errors; the
#      operator's fixed rules first, then the two project lines, then the
#      default line
#   5. logins over TCP with scram-sha-256, inside the cluster:
#        every role -> its own database                  OK
#        app_staging -> app_prod, app_prod -> app_staging REFUSED by pg_hba
#      plus the second barrier: CONNECT on the other database is not granted
#      (has_database_privilege = false)
#
# Passwords: never printed, never on a command line, never in a variable on
# the laptop. Each one goes Secret -> "base64 -d" -> pipe -> "kubectl exec -i"
# (stdin) -> the environment variable PGPASSWORD of psql inside the pod.
#
# Where psql runs: inside the PostgreSQL pod, connecting over TCP to
# 127.0.0.1:5432. A TCP connection is matched by the same "host" lines of
# pg_hba as one from another pod (the project lines apply to every address),
# so the result is the same, and no extra pod has to be started. The path
# through the Service galaxy-db-rw is proven by the PostSync Job
# galaxy-db-test (bash scripts/demo/db-test-job.sh), which logs in with the
# Secret galaxy-db-role-app-dev.
# Admin queries (steps 3 and 4) use the local "postgres" user on the pod's
# own socket (pg_hba "local ... peer", no password). Finishes in about 15 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq

NS=database
CLUSTER=galaxy-db
STORE=vault
ENVIRONMENTS=(dev staging prod)
TCP_HOST=127.0.0.1        # see the header: TCP inside the PostgreSQL pod

primary="$(kubectl get cluster "$CLUSTER" -n "$NS" -o jsonpath='{.status.currentPrimary}' 2>/dev/null || true)"
# Every lookup below that fails is recorded as a FAIL; the demo always
# reaches its summary.
verify "PostgreSQL cluster $NS/$CLUSTER found (primary: ${primary:-none})" test -n "$primary"

indent() { sed 's/^/    /'; }

# admin_sql <database> <statement>: run SQL as the local postgres user (socket, peer).
admin_sql() {
  [[ -n "$primary" ]] || return 1
  kubectl exec -n "$NS" "$primary" -c postgres -- \
    psql -X -q -v ON_ERROR_STOP=1 -t -A -F '|' -d "$1" -c "$2"
}

# login <secret> <database>: log in with the username/password of the Secret
# to <database> over TCP. Prints psql's answer (or error), returns psql's exit
# code. The password travels only through the pipe (stdin of kubectl exec).
login() {
  local user
  user="$(kubectl get secret "$1" -n "$NS" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)" \
    || { echo "Secret $NS/$1 not found"; return 1; }
  [[ -n "$primary" ]] || { echo "PostgreSQL cluster $NS/$CLUSTER not found"; return 1; }
  kubectl get secret "$1" -n "$NS" -o jsonpath='{.data.password}' | base64 -d \
    | kubectl exec -i -n "$NS" "$primary" -c postgres -- bash -c '
        IFS= read -r PGPASSWORD || true      # no newline at the end -> read returns 1, value is set
        export PGPASSWORD
        exec psql "host=$1 port=5432 sslmode=require connect_timeout=5 user=$2 dbname=$3" \
          -X -q -t -A -c "SELECT current_user || chr(64) || current_database()"
      ' login "$TCP_HOST" "$user" "$2" 2>&1
}

step "SecretStore $NS/$STORE (how ESO logs in to Vault)"
run kubectl get secretstore "$STORE" -n "$NS"
ready="$(kubectl get secretstore "$STORE" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
verify "SecretStore $STORE Ready (Vault login as database/eso-vault works)" test "$ready" = "True"
if [[ "$ready" != "True" ]]; then
  echo "    Vault sealed? Run: bash scripts/vault-unseal.sh"
fi

step "ExternalSecrets and the Secrets they write (values not shown)"
run kubectl get externalsecrets -n "$NS"
for env in "${ENVIRONMENTS[@]}"; do
  name="galaxy-db-role-app-$env"
  es="$(kubectl get externalsecret "$name" -n "$NS" -o json 2>/dev/null || echo '{}')"
  state="$(jq -r '[.status.conditions[]? | select(.type == "Ready") | "\(.status)/\(.reason)"] | first // "missing"' <<<"$es")"
  verify "ExternalSecret $name: Ready/SecretSynced (is: $state)" test "$state" = "True/SecretSynced"
  # Only metadata and the key names / lengths are read - never the values.
  info="$(kubectl get secret "$name" -n "$NS" -o json 2>/dev/null \
          | jq -r '[.type,
                    (.metadata.labels["cnpg.io/reload"] // "-"),
                    ([.metadata.ownerReferences[]? | select(.controller) | .kind] | first // "-"),
                    ((.data.username // "") | length > 0),
                    ((.data.password // "") | length > 0)] | @tsv' || true)"
  echo "    Secret $name: type, reload label, owner, has username, has password = ${info//$'\t'/ }"
  verify "Secret $name: basic-auth, cnpg.io/reload=true, owned by its ExternalSecret, username + password set" \
    test "$info" = $'kubernetes.io/basic-auth\ttrue\tExternalSecret\ttrue\ttrue'
done

step "Managed roles in the Cluster $CLUSTER (declared in Git, passwords from the Secrets)"
cluster="$(kubectl get cluster "$CLUSTER" -n "$NS" -o json 2>/dev/null || echo '{}')"
jq '.status.managedRolesStatus | {byStatus, cannotReconcile}' <<<"$cluster"
# role_reconciled <role> / none_unreconciled: read the Cluster status (JSON above).
role_reconciled() { jq -e --arg r "$1" '.status.managedRolesStatus.byStatus.reconciled // [] | index($r) != null' <<<"$cluster" >/dev/null; }
none_unreconciled() { jq -e '(.status.managedRolesStatus.cannotReconcile // {}) | length == 0' <<<"$cluster" >/dev/null; }
for env in "${ENVIRONMENTS[@]}"; do
  role="app_$env"
  verify "role $role reconciled by the operator" role_reconciled "$role"
  secret_rv="$(kubectl get secret "galaxy-db-role-app-$env" -n "$NS" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true)"
  role_rv="$(jq -r --arg r "$role" '.status.managedRolesStatus.passwordStatus[$r].resourceVersion // "-"' <<<"$cluster")"
  verify "role $role password set from the current Secret version ($role_rv = $secret_rv)" \
    test -n "$secret_rv" -a "$role_rv" = "$secret_rv"
done
verify "no role in cannotReconcile" none_unreconciled
echo "Role attributes in PostgreSQL (login, superuser, createdb, createrole):"
attrs="$(admin_sql postgres "SELECT rolname, rolcanlogin, rolsuper, rolcreatedb, rolcreaterole FROM pg_roles
                             WHERE rolname IN ('app_dev', 'app_staging', 'app_prod') ORDER BY rolname;")" || attrs="(query failed)"
indent <<<"$attrs"
verify "app_dev, app_staging, app_prod: login yes, superuser/createdb/createrole no" \
  test "$attrs" = $'app_dev|t|f|f|f\napp_prod|t|f|f|f\napp_staging|t|f|f|f'

step "pg_hba as PostgreSQL loaded it (first matching line wins)"
rules="$(admin_sql postgres "SELECT rule_number, type, array_to_string(database, ','), array_to_string(user_name, ','),
                             auth_method, coalesce(error, '') FROM pg_hba_file_rules ORDER BY rule_number;")" || rules=""
echo "    #|type|database|user|method|error"
indent <<<"$rules"
# Line numbers of: the last operator rule, the two project lines, the default line.
hba_order_ok() {
  awk -F'|' '
    $6 != ""                                                        { bad = 1 }
    $2 == "local" || $5 == "cert"                                   { fixed = $1 }
    $3 == "sameuser" && $4 == "app_dev,app_staging,app_prod" && $5 == "scram-sha-256" { same = $1 }
    $3 == "all" && $4 == "app_dev,app_staging,app_prod" && $5 == "reject"             { rej = $1 }
    $2 == "host" && $3 == "all" && $4 == "all"                      { def = $1 }
    END { exit !(!bad && fixed && same && rej && def && fixed < same && same < rej && rej < def) }
  ' <<<"$rules"
}
verify "no pg_hba errors; operator rules < sameuser line < reject line < default line" hba_order_ok

# refused_by_hba <psql output>: PostgreSQL refused the login because of a pg_hba "reject" line.
refused_by_hba() { grep -q 'pg_hba.conf rejects connection' <<<"$1"; }

step "Logins over TCP (scram-sha-256) with each role's own Secret"
for env in "${ENVIRONMENTS[@]}"; do
  out="$(login "galaxy-db-role-app-$env" "app_$env" || true)"
  echo "    app_$env -> app_$env: $out"
  verify "app_$env can log in to its own database app_$env" test "$out" = "app_$env@app_$env"
done
for pair in "staging prod" "prod staging"; do
  read -r from to <<<"$pair"
  out="$(login "galaxy-db-role-app-$from" "app_$to" || true)"
  echo "    app_$from -> app_$to: ${out##*FATAL:  }"
  verify "app_$from -> database app_$to REFUSED by pg_hba" refused_by_hba "$out"
done

step "Second barrier: CONNECT privilege (even if pg_hba allowed it)"
priv="$(admin_sql postgres "SELECT has_database_privilege('app_staging', 'app_prod', 'CONNECT'),
                                   has_database_privilege('app_prod', 'app_staging', 'CONNECT'),
                                   has_database_privilege('app_dev', 'app_prod', 'CONNECT');")" || priv="(query failed)"
echo "    CONNECT app_staging->app_prod, app_prod->app_staging, app_dev->app_prod: $priv"
verify "no app role holds CONNECT on another environment's database" test "$priv" = "f|f|f"

finish
