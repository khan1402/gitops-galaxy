#!/usr/bin/env bash
# vault-status.sh - review demo: Vault runs, is unsealed, and gives each identity only its own secrets.
#
# Runs on the WSL laptop, with kubectl connected to the cluster, after
# scripts/vault-init.sh (it reads the root token from
# security/secrets/vault-init.json):
#   bash scripts/demo/vault-status.sh
#
# Shows and checks, without changing anything that stays:
#   1. ArgoCD: Application vault Synced/Healthy, pod Ready, Raft volume Bound
#   2. Vault: initialized, UNSEALED, active, Raft storage, version 2.2.2
#   3. Configuration: kv-v2 at secret/, Kubernetes auth (API address)
#   4. Policies in Vault = the files in vault/policies/ (Git)
#   5. Kubernetes auth roles: each bound to ONE ServiceAccount in ONE
#      namespace, audience "vault", only its own policy
#   6. Stored secrets: the database login of each environment - key NAMES
#      and versions only, never a value
#   7. Least privilege by policy: Vault's own answer "what may this policy
#      do on this path" (a 60 s throw-away token per policy, revoked at once)
#   8. Kubernetes auth end to end: a real token of database/eso-vault logs
#      in, reads its secret, is refused a path outside its policy; wrong
#      namespace, wrong audience and wrong ServiceAccount are refused
# The temporary tokens (Kubernetes 10 min, Vault 60 s / 15 min) are never
# printed and are revoked at the end of their step.
# Finishes in about 15 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=../vault-lib.sh
. "$ROOT/scripts/vault-lib.sh"
need kubectl jq curl vault

POLICY_DIR="$ROOT/vault/policies"
WANT_VERSION=2.2.2                  # vault/values.yaml
ENVIRONMENTS=(dev staging prod)

step "ArgoCD: Application vault, pod, Raft volume"
state="$(wait_synced_healthy vault)"
verify "Application vault is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
run kubectl get pods,pvc -n "$VAULT_NAMESPACE"
pvc="$(kubectl get pvc data-vault-0 -n "$VAULT_NAMESPACE" -o jsonpath='{.status.phase} {.status.capacity.storage}' 2>/dev/null || true)"
verify "Raft volume data-vault-0 is Bound, 1Gi ($pvc)" test "$pvc" = "Bound 1Gi"

step "Vault server: initialized, unsealed, active"
if ! vault_connect; then
  check 1 "Vault reachable through kubectl port-forward"
  finish
fi
status="$(vault_seal_status)"
jq '{initialized, sealed, storage_type, version, cluster_name}' <<<"$status"
verify "initialized" test "$(jq -r '.initialized' <<<"$status")" = "true"
verify "storage = raft (integrated storage on the volume)" test "$(jq -r '.storage_type' <<<"$status")" = "raft"
verify "version $WANT_VERSION" test "$(jq -r '.version' <<<"$status")" = "$WANT_VERSION"
if [[ "$(jq -r '.sealed' <<<"$status")" != "false" ]]; then
  check 1 "UNSEALED - Vault is sealed: run  bash scripts/vault-unseal.sh  (needed after every VM boot)"
  finish
fi
check 0 "unsealed"
code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$VAULT_ADDR/v1/sys/health")"
verify "active (sys/health HTTP $code)" test "$code" = "200"

step "Configuration: secrets engine and auth method"
if ! vault_use_root_token; then
  check 1 "root token available ($VAULT_INIT_FILE)"
  finish
fi
engines="$(vault secrets list -format=json)"
jq -r 'to_entries[] | "  \(.key)  type=\(.value.type)  version=\(.value.options.version // "-")"' <<<"$engines"
verify "kv version 2 at secret/" test "$(jq -r '."secret/" | "\(.type) \(.options.version)"' <<<"$engines")" = "kv 2"
auths="$(vault auth list -format=json)"
jq -r 'to_entries[] | "  \(.key)  type=\(.value.type)"' <<<"$auths"
verify "Kubernetes auth enabled at kubernetes/" test "$(jq -r '."kubernetes/".type' <<<"$auths")" = "kubernetes"
host="$(vault read -format=json auth/kubernetes/config | jq -r '.data.kubernetes_host')"
verify "Kubernetes auth talks to the in-cluster API ($host)" test "$host" = "https://kubernetes.default.svc:443"

step "Policies: Vault = Git (vault/policies/)"
policies=()
for file in "$POLICY_DIR"/*.hcl; do
  name="$(basename "$file" .hcl)"
  policies+=("$name")
  live="$(vault read -format=json "sys/policies/acl/$name" 2>/dev/null | jq -r '.data.policy' || true)"
  echo "  $name: $(grep -c '^path' "$file") path rule(s): $(grep -o '^path "[^"]*"' "$file" | cut -d'"' -f2 | paste -sd' ')"
  verify "policy $name in Vault is the same as $file" test "$live" = "$(cat "$file")"
done

step "Kubernetes auth roles: one ServiceAccount, one namespace, one policy each"
for name in "${policies[@]}"; do
  role="$(vault read -format=json "auth/kubernetes/role/$name" 2>/dev/null | jq -c '.data' || echo '{}')"
  got="$(jq -r '"\(.bound_service_account_names | join(",")) \(.bound_service_account_namespaces | join(",")) \(.audience) \(.token_policies | join(","))"' <<<"$role" 2>/dev/null || true)"
  echo "  role $name: ServiceAccount $(cut -d' ' -f1 <<<"$got") in namespace $(cut -d' ' -f2 <<<"$got"), audience $(cut -d' ' -f3 <<<"$got") -> policy $(cut -d' ' -f4 <<<"$got"), token ttl $(jq -r '.token_ttl' <<<"$role") s"
  verify "role $name accepts only $name/eso-vault (audience vault) and gives only policy $name" \
    test "$got" = "eso-vault $name vault $name"
done

step "Stored secrets (key names only - values are never shown)"
for env in "${ENVIRONMENTS[@]}"; do
  path="gitops-galaxy/$env/database"
  meta="$(vault kv get -format=json -mount=secret "$path" 2>/dev/null \
          | jq -c '{keys: (.data.data | keys), version: .data.metadata.version, created: .data.metadata.created_time}' || true)"
  echo "  secret/$path: ${meta:-missing}"
  [[ -n "$meta" ]] || meta='{}'
  verify "secret/$path has username, password, dbname, host, port" \
    test "$(jq -r '(.keys // []) | join(",")' <<<"$meta")" = "dbname,host,password,port,username"
done

step "Least privilege: what each policy may do (Vault's own answer)"
# capabilities <policy> <path>: create a 60 s token with ONLY that policy, ask
# Vault for its capabilities on the path, revoke it. The token goes through
# pipes and stdin ("token=-"), never onto a command line.
capabilities() {
  local token caps
  token="$(vault token create -orphan -no-default-policy -policy="$1" -ttl=60s -field=token)"
  caps="$(printf '%s' "$token" | vault write -format=json sys/capabilities token=- paths="secret/data/$2" \
          | jq -r '.data.capabilities | join(",")')"
  printf '%s' "$token" | vault write auth/token/revoke token=- >/dev/null
  echo "$caps"
}
# policy  path                                   expected
cases=(
  "app-staging gitops-galaxy/staging/database    read"
  "app-staging gitops-galaxy/prod/database       deny"
  "app-staging gitops-galaxy/dev/database        deny"
  "app-prod    gitops-galaxy/prod/database       read"
  "app-prod    gitops-galaxy/staging/database    deny"
  "app-dev     gitops-galaxy/dev/database        read"
  "app-dev     gitops-galaxy/prod/database       deny"
  "database    gitops-galaxy/prod/database       read"
  "database    gitops-galaxy/staging/other       deny"
)
for c in "${cases[@]}"; do
  read -r policy path want <<<"$c"
  got="$(capabilities "$policy" "$path" 2>/dev/null || echo error)"
  verify "policy $policy on secret/$path: $got (expected $want)" test "$got" = "$want"
done

step "Kubernetes auth end to end (ServiceAccount token -> Vault login)"
# login <role> <namespace> <serviceaccount> [audience]: a real, short-lived
# Kubernetes token (TokenRequest, 10 min = the minimum) -> Vault login.
# Prints Vault's JSON answer on success, the error text on failure.
login() {
  local jwt args=(create token "$3" -n "$2" --duration 10m)
  [[ -n "${4:-}" ]] && args+=(--audience "$4")
  jwt="$(kubectl "${args[@]}")" || return 1
  printf '%s' "$jwt" | vault write -format=json auth/kubernetes/login role="$1" jwt=- 2>&1
}
if ! kubectl get serviceaccount eso-vault -n database >/dev/null 2>&1; then
  check 1 "ServiceAccount database/eso-vault exists (ArgoCD Application database, database/eso-vault-serviceaccount.yaml)"
else
  answer="$(login database database eso-vault vault || true)"
  token="$(jq -r '.auth.client_token // empty' <<<"$answer" 2>/dev/null || true)"
  if [[ -z "$token" ]]; then
    echo "$answer" | tail -3
    check 1 "database/eso-vault (audience vault) logs in with role database"
  else
    jq '{policies: .auth.policies, lease_seconds: .auth.lease_duration, service_account: .auth.metadata.service_account_name, namespace: .auth.metadata.service_account_namespace}' <<<"$answer"
    check 0 "database/eso-vault (audience vault) logs in with role database - Vault checked the token with the Kubernetes API (TokenReview)"
    verify "the login token has only the policies default + database" \
      test "$(jq -r '.auth.policies | sort | join(",")' <<<"$answer")" = "database,default"
    # Use the login token (only for these two commands) like the External Secrets Operator will.
    keys="$(VAULT_TOKEN="$token" vault kv get -format=json -mount=secret gitops-galaxy/staging/database 2>/dev/null \
            | jq -r '.data.data | keys | join(",")' || true)"
    verify "with it: read secret/gitops-galaxy/staging/database (keys: ${keys:-none})" \
      test "$keys" = "dbname,host,password,port,username"
    denied="$(VAULT_TOKEN="$token" vault kv get -mount=secret gitops-galaxy/staging/other 2>&1 || true)"
    verify "with it: secret/gitops-galaxy/staging/other is refused (403 permission denied)" grep -q "permission denied" <<<"$denied"
    VAULT_TOKEN="$token" vault token revoke -self >/dev/null 2>&1 || true
  fi
  answer="$(login app-staging database eso-vault vault || true)"
  verify "the same token with role app-staging is refused: namespace not authorized" grep -q "namespace not authorized" <<<"$answer"
  answer="$(login database database eso-vault || true)"
  echo "  without audience vault: $(grep -o 'invalid audience[^"]*\|aud[^"]*' <<<"$answer" | head -1)"
  verify "a token for the Kubernetes API audience (not 'vault') is refused" grep -q "403" <<<"$answer"
  answer="$(login database database default vault || true)"
  verify "ServiceAccount database/default is refused: service account name not authorized" \
    grep -q "service account name not authorized" <<<"$answer"
fi

finish
