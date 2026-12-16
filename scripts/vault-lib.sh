#!/usr/bin/env bash
# vault-lib.sh - shared helpers for the Vault scripts. Sourced, never run on its own:
#   . "$ROOT/scripts/vault-lib.sh"
#
# Used on the WSL laptop by scripts/vault-init.sh, scripts/vault-unseal.sh and
# scripts/demo/vault-status.sh (eso_refresh: only by vault-init.sh and
# vault-unseal.sh). Needs kubectl (connected to the cluster), curl,
# jq and the vault CLI (scripts/install-tools.sh). The caller sets ROOT (the
# repository folder) before sourcing.
#
# How the laptop reaches Vault: "kubectl port-forward" from 127.0.0.1:18200 to
# the pod vault-0, through the Kubernetes API (TLS). Not through the Ingress:
# the unseal key and the root token must never cross the home network as
# plain HTTP.
#
# Secret values never appear on a command line (visible in "ps"): they go
# from the file security/secrets/vault-init.json into a pipe (jq -> curl
# --data @-), or into the VAULT_TOKEN environment variable of this script only.
#
# vault_connect sets an EXIT trap (stops the port-forward). A script that
# sources this file must not set its own EXIT trap.

VAULT_NAMESPACE=vault
VAULT_POD=vault-0
VAULT_LOCAL_PORT="${VAULT_LOCAL_PORT:-18200}"   # override only for tests (validate.sh)
VAULT_INIT_FILE="${VAULT_INIT_FILE:-$ROOT/security/secrets/vault-init.json}"
export VAULT_ADDR="http://127.0.0.1:$VAULT_LOCAL_PORT"
VAULT_PF_PID=""

# vault_connect: start the port-forward and wait until Vault answers (max 15 s).
# Returns 1 with a message if the pod is missing or the port is taken.
vault_connect() {
  local i code
  if ! kubectl get pod "$VAULT_POD" -n "$VAULT_NAMESPACE" >/dev/null 2>&1; then
    echo "ERROR: pod $VAULT_NAMESPACE/$VAULT_POD not found - is the ArgoCD Application 'vault' deployed?" >&2
    return 1
  fi
  kubectl port-forward -n "$VAULT_NAMESPACE" "pod/$VAULT_POD" "$VAULT_LOCAL_PORT:8200" >/dev/null 2>&1 &
  VAULT_PF_PID=$!
  trap vault_disconnect EXIT
  for ((i = 0; i < 30; i++)); do
    # Any of Vault's health codes means "Vault answers" (200 active, 429
    # standby, 472/473 DR/perf standby, 501 not initialized, 503 sealed).
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 2 "$VAULT_ADDR/v1/sys/health" || true)"
    [[ "$code" =~ ^(200|429|472|473|501|503)$ ]] && return 0
    if ! kill -0 "$VAULT_PF_PID" 2>/dev/null; then
      echo "ERROR: kubectl port-forward stopped - is port $VAULT_LOCAL_PORT already in use (an old port-forward)?" >&2
      return 1
    fi
    sleep 0.5
  done
  echo "ERROR: Vault does not answer on $VAULT_ADDR after 15 s" >&2
  return 1
}

vault_disconnect() {
  if [[ -n "$VAULT_PF_PID" ]]; then kill "$VAULT_PF_PID" 2>/dev/null || true; fi
}

# vault_seal_status: JSON of /v1/sys/seal-status (no token needed):
# initialized, sealed, version, storage_type, ...
vault_seal_status() { curl -sf -m 5 "$VAULT_ADDR/v1/sys/seal-status"; }

# vault_unseal: unseal with the key from the init file. Does nothing if Vault
# is already unsealed. The key goes file -> jq -> pipe -> curl, never on a
# command line and never to the screen.
vault_unseal() {
  local sealed
  sealed="$(vault_seal_status | jq -r '.sealed')"
  if [[ "$sealed" == "false" ]]; then
    echo "    already unsealed"
    return 0
  fi
  if [[ ! -f "$VAULT_INIT_FILE" ]]; then
    echo "ERROR: $VAULT_INIT_FILE not found - it holds the unseal key (scripts/vault-init.sh writes it)" >&2
    return 1
  fi
  sealed="$(jq -c '{key: .keys_base64[0]}' "$VAULT_INIT_FILE" \
            | curl -sf -m 10 -X PUT --data @- "$VAULT_ADDR/v1/sys/unseal" | jq -r '.sealed')"
  if [[ "$sealed" != "false" ]]; then
    echo "ERROR: Vault is still sealed - is $VAULT_INIT_FILE from THIS Vault?" >&2
    return 1
  fi
  echo "    unsealed"
}

# vault_wait_active: after unsealing, Raft elects this node as leader; until
# then writes fail. Wait until /v1/sys/health says "active" (HTTP 200), max 30 s.
vault_wait_active() {
  local i
  for ((i = 0; i < 60; i++)); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -m 2 "$VAULT_ADDR/v1/sys/health")" == "200" ]] && return 0
    sleep 0.5
  done
  echo "ERROR: Vault did not become active within 30 s" >&2
  return 1
}

# vault_use_root_token: export VAULT_TOKEN (read by the vault CLI) from the
# init file. Only for this script's process and its children.
vault_use_root_token() {
  if [[ ! -f "$VAULT_INIT_FILE" ]]; then
    echo "ERROR: $VAULT_INIT_FILE not found - it holds the root token (scripts/vault-init.sh writes it)" >&2
    return 1
  fi
  VAULT_TOKEN="$(jq -r '.root_token' "$VAULT_INIT_FILE")"
  export VAULT_TOKEN
}

# eso_refresh: make the External Secrets Operator read Vault again NOW.
# Why: while Vault is sealed or not configured yet, every ESO attempt fails,
# and the Kubernetes controller retries with a growing pause (up to about
# 16 min). ESO also skips an ExternalSecret while its SecretStore is not
# Ready (the "flood gate", on by default in v2.15.0). Changing an annotation
# is a new event: the controller handles it at once, and a success resets
# the pause. Order: SecretStores first, wait until Ready (max 30 s), then the
# ExternalSecrets. Only metadata is changed - no secret value is read here.
# Never fails the calling script: problems are printed as WARN lines.
eso_refresh() {
  local stamp namespaces ns
  stamp="$(date +%s)"
  namespaces="$(kubectl get secretstores -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null | sort -u || true)"
  if [[ -z "$namespaces" ]]; then
    echo "    no SecretStores in the cluster yet - nothing to refresh"
    return 0
  fi
  for ns in $namespaces; do
    kubectl annotate secretstores --all -n "$ns" "force-sync=$stamp" --overwrite >/dev/null \
      || { echo "    WARN: could not annotate the SecretStores in $ns"; continue; }
    if kubectl wait secretstores --all -n "$ns" --for=condition=Ready --timeout=30s >/dev/null 2>&1; then
      echo "    $ns: SecretStore(s) Ready"
    else
      echo "    WARN: $ns: SecretStore(s) not Ready after 30 s - see: kubectl describe secretstores -n $ns"
    fi
    if kubectl annotate externalsecrets --all -n "$ns" "force-sync=$stamp" --overwrite >/dev/null 2>&1; then
      echo "    $ns: ExternalSecrets asked to sync now"
    else
      echo "    WARN: could not annotate the ExternalSecrets in $ns"
    fi
  done
}
