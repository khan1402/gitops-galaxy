#!/usr/bin/env bash
# secret-rotation.sh - review demo: rotate one environment's database password in Vault ONLY and watch it reach PostgreSQL and the running backend, with no restart.
#
# Runs on the WSL laptop (kubectl, jq, curl, openssl and the vault CLI;
# kubectl connected to the cluster), after scripts/vault-init.sh (the root
# token is read from security/secrets/vault-init.json through vault-lib.sh):
#   bash scripts/demo/secret-rotation.sh                    # staging (default)
#   bash scripts/demo/secret-rotation.sh dev
#   bash scripts/demo/secret-rotation.sh prod --yes         # prod only with --yes
#   bash scripts/demo/secret-rotation.sh staging --no-force # let ESO find the change by itself
# Vault must be unsealed (after a VM boot: bash scripts/vault-unseal.sh).
#
# This demo CHANGES the environment's database password (a new random one).
# It can be run again: each run is one more rotation. Nothing in Git changes.
#
# The chain it shows (one environment <env>, the role app_<env>):
#   Vault secret/gitops-galaxy/<env>/database      written here, and ONLY here
#     -> ExternalSecret database/galaxy-db-role-app-<env>  -> Secret (same name)
#          -> CloudNativePG: ALTER ROLE app_<env> (label cnpg.io/reload=true;
#             proof: managedRolesStatus.passwordStatus.<role>.resourceVersion
#             = the new resourceVersion of the Secret)
#     -> ExternalSecret app-<env>/gitops-galaxy-db-<env> -> Secret (same name)
#          -> the file /var/run/secrets/database/password inside the RUNNING
#             backend pod (a Secret volume; the kubelet updates it in place
#             on its next sync, about 60-90 s; same pod, no restart)
#
# Steps:
#   1. Before: SHA-256 hashes (never values) of the password in Vault, in both
#      Secrets and in the file inside each backend pod; all must be equal;
#      the current password logs in. Pods (UID + restarts) and the other two
#      environments' hashes are recorded.
#   2. Rotate: "openssl rand -hex 24 | vault kv patch ... password=-" - the new
#      password goes from openssl through a pipe into Vault's stdin; it is
#      never in a variable, a file or on a command line. Then the two
#      ExternalSecrets get a "force-sync" annotation (ESO reads Vault at once);
#      with --no-force the demo waits for ESO's own refreshInterval (1m).
#   3. The chain, polled every 3 s, each step with its time after the Vault write.
#   4. After: the NEW password logs in, the OLD one is refused ("password
#      authentication failed").
#   5. Nothing else changed: same pods (UID + restartCount) - backend pods of
#      all environments and the PostgreSQL pod; the other environments'
#      password hashes in Vault and in their Secrets are unchanged.
#
# Passwords and tokens: never printed, never on a command line, never in a
# file. The OLD password is needed after the rotation (to show that it is
# refused), so it is kept in one shell variable of this script only (not
# exported, so no child process sees it in its environment) and given to psql
# through stdin ("printf" is a bash builtin - no process with it as an
# argument). The new password is read from the Secret into a pipe, as in
# db-secrets.sh. Only the first 12 characters of the SHA-256 hashes are shown.
#
# Time: about 1.5-2.5 min - mostly the kubelet's Secret volume sync, which
# cannot be forced (with --no-force up to one more minute). Real cluster
# timings are recorded in docs/build-log.md (Step 5f).
set -euo pipefail

usage() {
  echo "usage: bash scripts/demo/secret-rotation.sh [dev|staging|prod] [--yes] [--no-force]" >&2
  exit 1
}

# Arguments are checked first, before any tool or cluster is touched: a
# refused run changes nothing and contacts nothing.
ENV_NAME=staging
YES=false
FORCE=true
for arg in "$@"; do
  case "$arg" in
    dev|staging|prod) ENV_NAME="$arg" ;;
    --yes) YES=true ;;
    --no-force) FORCE=false ;;
    *) usage ;;
  esac
done
if [[ "$ENV_NAME" == prod && "$YES" != true ]]; then
  echo "REFUSED: this demo changes the live database password of prod. Run it on dev or staging," >&2
  echo "         or confirm with: bash scripts/demo/secret-rotation.sh prod --yes" >&2
  exit 1
fi

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=../vault-lib.sh
. "$ROOT/scripts/vault-lib.sh"
need kubectl jq curl openssl vault sha256sum base64

DEMO_TARGET_SECONDS=180          # read by finish (lib.sh): this demo's time target
ENVIRONMENTS=(dev staging prod)
DB_NS=database
DB_CLUSTER=galaxy-db
APP_NS="app-$ENV_NAME"
ROLE="app_$ENV_NAME"
VAULT_PATH="gitops-galaxy/$ENV_NAME/database"   # kv v2 under mount secret/
DB_SECRET="galaxy-db-role-app-$ENV_NAME"        # database/vault-secrets.yaml
APP_SECRET="gitops-galaxy-db-$ENV_NAME"         # chart: values-<env>.yaml database.secretName
BACKEND_SELECTOR=app.kubernetes.io/component=backend
POLL="${ROTATION_POLL_SECONDS:-3}"              # overridden only by validate.sh
# Max wait for the whole chain after the Vault write: the ESO sync (seconds,
# or up to 1 min without force), the operator (seconds), then the kubelet
# (about 60-90 s, up to its sync period + cache time).
if [[ "$FORCE" == true ]]; then CHAIN_TIMEOUT=150; else CHAIN_TIMEOUT=210; fi
CHAIN_TIMEOUT="${ROTATION_TIMEOUT:-$CHAIN_TIMEOUT}"

# --- read-only helpers: hashes and versions, never values ---------------------

# sha <cmd...>: run a command whose output is a password, print only its
# SHA-256 (64 hex), or "missing" if the command fails (pipefail).
sha() {
  local out
  if out="$("$@" 2>/dev/null | sha256sum | cut -d' ' -f1)"; then echo "$out"; else echo missing; fi
}
vault_password() { vault kv get -format=json -mount=secret "gitops-galaxy/$1/database" | jq -je '.data.data.password'; }
secret_password() { kubectl get secret "$2" -n "$1" -o jsonpath='{.data.password}' | base64 -d; }
short() { echo "${1:0:12}"; }
indent() { sed 's/^/    /'; }

vault_version() {
  vault kv get -format=json -mount=secret "$VAULT_PATH" 2>/dev/null | jq -r '.data.metadata.version' || echo "?"
}
secret_rv() { kubectl get secret "$2" -n "$1" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true; }
es_refresh_time() { kubectl get externalsecret "$2" -n "$1" -o jsonpath='{.status.refreshTime}' 2>/dev/null || true; }
# cnpg_password_rv: the Secret resourceVersion the operator last set the role's password from.
cnpg_password_rv() {
  kubectl get cluster "$DB_CLUSTER" -n "$DB_NS" -o json 2>/dev/null \
    | jq -r --arg r "$ROLE" '.status.managedRolesStatus.passwordStatus[$r].resourceVersion // ""' || true
}

# The SHA-256 of the password FILE inside one backend pod (computed in the pod;
# only the hash leaves it).
# shellcheck disable=SC2016  # Python code, no shell expansion wanted
FILE_HASH='
import hashlib, os
p = os.environ.get("DATABASE_PASSWORD_FILE", "")
print(hashlib.sha256(open(p, "rb").read()).hexdigest() if p and os.path.isfile(p) else "-")
'
pod_file_hash() {
  local out
  out="$(kubectl exec -n "$APP_NS" "$1" -c backend -- python -c "$FILE_HASH" 2>/dev/null || true)"
  echo "${out:--}"
}

# pod_snapshot: "<namespace>/<pod> uid=<uid> restarts=<n>" for the backend
# pods of all environments and the PostgreSQL pod(s). The frontend pods are
# left out: they have no database login, and the HPA may add or remove them.
pod_snapshot() {
  local ns sel
  for ns in app-dev app-staging app-prod "$DB_NS"; do
    if [[ "$ns" == "$DB_NS" ]]; then sel="cnpg.io/cluster=$DB_CLUSTER"; else sel="$BACKEND_SELECTOR"; fi
    kubectl get pods -n "$ns" -l "$sel" -o json 2>/dev/null \
      | jq -r --arg ns "$ns" '.items[] | "\($ns)/\(.metadata.name) uid=\(.metadata.uid) restarts=\([.status.containerStatuses[]?.restartCount] | add // 0)"' \
      || echo "$ns: lookup failed"
  done
}

# other_hashes: the password hashes of the OTHER environments (Vault, both Secrets).
other_hashes() {
  local e
  for e in "${ENVIRONMENTS[@]}"; do
    [[ "$e" == "$ENV_NAME" ]] && continue
    echo "$e vault=$(short "$(sha vault_password "$e")") database=$(short "$(sha secret_password "$DB_NS" "galaxy-db-role-app-$e")") app=$(short "$(sha secret_password "app-$e" "gitops-galaxy-db-$e")")"
  done
}

# login: log in as the role to its own database over TCP inside the
# PostgreSQL pod (as in db-secrets.sh). The password comes on STDIN; psql
# gets it as PGPASSWORD inside the pod. Prints psql's answer or error.
login() {
  [[ -n "$primary" ]] || { echo "PostgreSQL cluster $DB_NS/$DB_CLUSTER not found"; return 1; }
  kubectl exec -i -n "$DB_NS" "$primary" -c postgres -- bash -c '
      IFS= read -r PGPASSWORD || true      # no newline at the end -> read returns 1, value is set
      export PGPASSWORD
      exec psql "host=127.0.0.1 port=5432 sslmode=require connect_timeout=5 user=$1 dbname=$1" \
        -X -q -t -A -c "SELECT current_user || chr(64) || current_database()"
    ' login "$ROLE" 2>&1
}
refused_password() { grep -q 'password authentication failed' <<<"$1"; }

# --- 1. Before -------------------------------------------------------------------

echo "Rotating the database password of $ENV_NAME (role $ROLE)."
echo "==> Connecting to Vault (kubectl port-forward -> $VAULT_ADDR)"
if ! vault_connect; then
  check 1 "Vault reachable through kubectl port-forward"
  finish
fi
if ! vault_use_root_token; then
  check 1 "root token available ($VAULT_INIT_FILE)"
  finish
fi
primary="$(kubectl get cluster "$DB_CLUSTER" -n "$DB_NS" -o jsonpath='{.status.currentPrimary}' 2>/dev/null || true)"
mapfile -t BACKEND_PODS < <(kubectl get pods -n "$APP_NS" -l "$BACKEND_SELECTOR" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)

step "Before: the $ENV_NAME password in every place (SHA-256, first 12 characters - never the value)"
old_vault="$(sha vault_password "$ENV_NAME")"
old_db="$(sha secret_password "$DB_NS" "$DB_SECRET")"
old_app="$(sha secret_password "$APP_NS" "$APP_SECRET")"
old_version="$(vault_version)"
old_db_rv="$(secret_rv "$DB_NS" "$DB_SECRET")"
old_app_rv="$(secret_rv "$APP_NS" "$APP_SECRET")"
old_cnpg_rv="$(cnpg_password_rv)"
old_es_db="$(es_refresh_time "$DB_NS" "$DB_SECRET")"
old_es_app="$(es_refresh_time "$APP_NS" "$APP_SECRET")"
printf '  %-58s %s\n' "Vault secret/$VAULT_PATH (version $old_version)" "$(short "$old_vault")"
printf '  %-58s %s\n' "Secret $DB_NS/$DB_SECRET (rv $old_db_rv)" "$(short "$old_db")"
printf '  %-58s %s\n' "Secret $APP_NS/$APP_SECRET (rv $old_app_rv)" "$(short "$old_app")"
echo "  CloudNativePG: role $ROLE password set from Secret rv ${old_cnpg_rv:-none}"
before_ok=true
[[ "$old_vault" != missing && "$old_db" == "$old_vault" && "$old_app" == "$old_vault" ]] || before_ok=false
[[ -n "$old_db_rv" && "$old_cnpg_rv" == "$old_db_rv" ]] || before_ok=false
if [[ "${#BACKEND_PODS[@]}" -eq 0 ]]; then
  echo "  no backend pod found in $APP_NS"
  before_ok=false
fi
for pod in "${BACKEND_PODS[@]}"; do
  h="$(pod_file_hash "$pod")"
  printf '  %-58s %s\n' "file in pod $APP_NS/$pod" "$(short "$h")"
  [[ "$h" == "$old_vault" ]] || before_ok=false
done
verify "start state consistent: Vault = both Secrets = file in every backend pod, operator on the current Secret" test "$before_ok" = true
if [[ "$before_ok" != true ]]; then
  echo "    Not rotated: an earlier change is still on its way (wait a minute and run again), or a part is down (envs-status.sh, db-secrets.sh)."
  finish
fi

# The old password, for step 4 only: in this variable, never exported or printed.
old_password="$(secret_password "$APP_NS" "$APP_SECRET" 2>/dev/null || true)"
out="$(printf '%s' "$old_password" | login || true)"
echo "  login as $ROLE with the current password: ${out##*FATAL:  }"
verify "the current password logs in ($ROLE@$ROLE)" test "$out" = "$ROLE@$ROLE"

pods_before="$(pod_snapshot)"
others_before="$(other_hashes)"
echo "  pods recorded (backend pods of all environments + PostgreSQL):"
indent <<<"$pods_before"
echo "  other environments recorded:"
indent <<<"$others_before"

# --- 2. Rotate -------------------------------------------------------------------

step "Rotate: a new random password, written to Vault ONLY"
echo "  \$ openssl rand -hex 24 | vault kv patch -mount=secret $VAULT_PATH password=-"
echo "    (pipe into stdin: the value is never in a variable, a file or on a command line;"
echo "     \"patch\" changes only the key password - username, dbname, host, port stay)"
T0=$SECONDS
if ! openssl rand -hex 24 | tr -d '\n' | vault kv patch -mount=secret "$VAULT_PATH" password=- >/dev/null; then
  check 1 "new password written to Vault"
  finish
fi
new_vault="$(sha vault_password "$ENV_NAME")"
new_version="$(vault_version)"
printf '  %-58s %s\n' "Vault secret/$VAULT_PATH (version $new_version)" "$(short "$new_vault")"
verify "Vault has a new password (version $old_version -> $new_version, hash changed)" \
  test "$new_vault" != missing -a "$new_vault" != "$old_vault" -a "$new_version" != "$old_version"
user_after="$(vault kv get -mount=secret -field=username "$VAULT_PATH" 2>/dev/null || true)"
verify "the other keys are kept (username = $ROLE)" test "$user_after" = "$ROLE"

if [[ "$FORCE" == true ]]; then
  # Only these two ExternalSecrets: a changed annotation is a new event, so
  # ESO reads Vault at once (instead of at the next refreshInterval). The
  # other environments' ExternalSecrets are not touched.
  stamp="$(date +%s)"
  echo "  ESO: force-sync on the two ExternalSecrets of $ENV_NAME (else ESO reads Vault every refreshInterval = 1m)"
  run kubectl annotate externalsecret "$DB_SECRET" -n "$DB_NS" "force-sync=$stamp" --overwrite
  run kubectl annotate externalsecret "$APP_SECRET" -n "$APP_NS" "force-sync=$stamp" --overwrite
else
  interval="$(kubectl get externalsecret "$APP_SECRET" -n "$APP_NS" -o jsonpath='{.spec.refreshInterval}' 2>/dev/null || true)"
  echo "  ESO: no force-sync - waiting for ESO's own refreshInterval (${interval:-unknown}) to find the change"
fi

# --- 3. The chain ----------------------------------------------------------------

step "The chain: Vault -> ESO -> Secrets -> CloudNativePG -> file in the running backend pod (polled every $POLL s, max $CHAIN_TIMEOUT s)"
declare -A seen=()
new_db_rv=""
seen_app=0
last_print=0
event() { printf '  +%3d s  %s\n' "$1" "$2"; }
while true; do
  el=$((SECONDS - T0))
  if [[ -z "${seen[db]:-}" && "$(sha secret_password "$DB_NS" "$DB_SECRET")" == "$new_vault" ]]; then
    seen[db]=$el
    new_db_rv="$(secret_rv "$DB_NS" "$DB_SECRET")"
    event "$el" "Secret $DB_NS/$DB_SECRET: rv $old_db_rv -> $new_db_rv, hash $(short "$new_vault") (= Vault)"
  fi
  if [[ -z "${seen[app]:-}" && "$(sha secret_password "$APP_NS" "$APP_SECRET")" == "$new_vault" ]]; then
    seen[app]=$el
    seen_app=$el
    event "$el" "Secret $APP_NS/$APP_SECRET: rv $old_app_rv -> $(secret_rv "$APP_NS" "$APP_SECRET"), hash $(short "$new_vault") (= Vault)"
  fi
  if [[ -n "${seen[db]:-}" && -z "${seen[cnpg]:-}" && "$(cnpg_password_rv)" == "$new_db_rv" ]]; then
    seen[cnpg]=$el
    event "$el" "CloudNativePG: role $ROLE passwordStatus.resourceVersion = $new_db_rv (the new Secret) - ALTER ROLE done"
  fi
  if [[ -n "${seen[app]:-}" ]]; then
    for pod in "${BACKEND_PODS[@]}"; do
      [[ -n "${seen[file:$pod]:-}" ]] && continue
      if [[ "$(pod_file_hash "$pod")" == "$new_vault" ]]; then
        seen[file:$pod]=$el
        lag=$((el - seen_app))
        event "$el" "file in RUNNING pod $APP_NS/$pod changed ($lag s after its Secret - kubelet sync)"
      fi
    done
  fi
  waiting=()
  for key in db app cnpg; do [[ -n "${seen[$key]:-}" ]] || waiting+=("$key"); done
  for pod in "${BACKEND_PODS[@]}"; do [[ -n "${seen[file:$pod]:-}" ]] || waiting+=("file:$pod"); done
  [[ "${#waiting[@]}" -eq 0 ]] && break
  (( el >= CHAIN_TIMEOUT )) && break
  if (( el - last_print >= 15 )); then
    printf '  %4d s  waiting for: %s\n' "$el" "${waiting[*]}"
    last_print=$el
  fi
  sleep "$POLL"
done

echo "  ExternalSecret refreshTime (last read of Vault):"
echo "    $DB_NS/$DB_SECRET: ${old_es_db:-none} -> $(es_refresh_time "$DB_NS" "$DB_SECRET")"
echo "    $APP_NS/$APP_SECRET: ${old_es_app:-none} -> $(es_refresh_time "$APP_NS" "$APP_SECRET")"
verify "ESO wrote the new password into $DB_NS/$DB_SECRET (after ${seen[db]:-—} s)" test -n "${seen[db]:-}"
verify "ESO wrote the new password into $APP_NS/$APP_SECRET (after ${seen[app]:-—} s)" test -n "${seen[app]:-}"
verify "CloudNativePG set the role's password from the new Secret version (after ${seen[cnpg]:-—} s)" test -n "${seen[cnpg]:-}"
for pod in "${BACKEND_PODS[@]}"; do
  verify "the password file in the running pod $pod changed in place (after ${seen[file:$pod]:-—} s)" test -n "${seen[file:$pod]:-}"
done

# --- 4. After: new password works, old one is refused ----------------------------

step "After: the NEW password logs in, the OLD one is refused"
out="$(secret_password "$APP_NS" "$APP_SECRET" 2>/dev/null | login || true)"
echo "  login as $ROLE with the new password (from $APP_NS/$APP_SECRET): ${out##*FATAL:  }"
verify "the NEW password logs in ($ROLE@$ROLE)" test "$out" = "$ROLE@$ROLE"
out="$(printf '%s' "$old_password" | login || true)"
unset old_password
echo "  login as $ROLE with the OLD password: ${out##*FATAL:  }"
verify "the OLD password is refused (password authentication failed)" refused_password "$out"

# --- 5. Nothing else changed ------------------------------------------------------

step "Nothing else changed: no pod restarted, the other environments untouched"
pods_after="$(pod_snapshot)"
if [[ "$pods_after" == "$pods_before" ]]; then
  echo "  same pods, same UIDs, same restart counts:"
  indent <<<"$pods_after"
else
  echo "  changed pods (- before, + after):"
  diff <(echo "$pods_before") <(echo "$pods_after") | grep '^[<>]' | sed 's/^</    -/; s/^>/    +/' || true
fi
verify "no pod was restarted or replaced (backend pods of all environments + PostgreSQL: UID + restartCount)" \
  test "$pods_after" = "$pods_before"
others_after="$(other_hashes)"
indent <<<"$others_after"
verify "the other environments' passwords are unchanged (Vault + both Secrets, hashes)" test "$others_after" = "$others_before"

echo
echo "Measured (seconds after the Vault write): Secret $DB_SECRET ${seen[db]:-—}, Secret $APP_SECRET ${seen[app]:-—}, PostgreSQL role ${seen[cnpg]:-—}, file in pod(s): $(for p in "${BACKEND_PODS[@]}"; do printf '%s ' "${seen[file:$p]:-—}"; done)"
finish
