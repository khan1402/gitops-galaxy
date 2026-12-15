#!/usr/bin/env bash
# create-ci-token.sh - token of the ArgoCD user "ci" for Jenkins, stored as a Kubernetes Secret.
#
# Runs on the WSL laptop, with kubectl connected to the cluster and the argocd
# CLI logged in as admin (only admin may create tokens for other users):
#   argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin
#   bash scripts/create-ci-token.sh
# Run it once after "scripts/install-argocd.sh" created the user ci, and again
# to renew the token (before it expires, or when it may have leaked).
#
# What it does:
#   1. checks: logged in as admin, user ci exists with the apiKey capability
#   2. deletes the previous Jenkins token of ci (token id "jenkins"), if any:
#      a renewed token replaces the old one, which stops working at once
#   3. lets ArgoCD generate a new token (valid 180 days) - kept only in a shell
#      variable: never printed, never in a file, never on a command line
#   4. stores it in the Secret cicd/jenkins-argocd-token (key ARGOCD_CI_TOKEN),
#      which Jenkins mounts at /var/jenkins_secrets (manifests/cicd/statefulset.yaml)
#   5. checks the new token: ArgoCD answers "user ci" for it
#   6. restarts Jenkins: Configuration as Code reads the credential
#      "argocd-ci-token" only at start
#
# What the token may do is set by ArgoCD RBAC (argocd/install/values.yaml,
# role ci): get + sync on gitops-galaxy/*, get on bootstrap/root - nothing else.
# Safe to run again (idempotent: always exactly one token "jenkins").
set -euo pipefail

NS=cicd
SECRET=jenkins-argocd-token
ACCOUNT=ci
TOKEN_ID=jenkins
EXPIRES=180d

for tool in kubectl argocd jq; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done

echo "==> 1/6 Checks"
user="$(argocd account get-user-info -o json 2>/dev/null | jq -r 'select(.loggedIn) | .username' || true)"
[[ "$user" == "admin" ]] || {
  echo "ERROR: the argocd CLI must be logged in as admin (now: '${user:-not logged in}'):"
  echo "  argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin"
  exit 1
}
account="$(argocd account get --account "$ACCOUNT" -o json 2>/dev/null || true)"
[[ -n "$account" ]] || { echo "ERROR: ArgoCD user '$ACCOUNT' not found - run scripts/install-argocd.sh first"; exit 1; }
jq -e '.capabilities | index("apiKey")' <<<"$account" >/dev/null \
  || { echo "ERROR: user '$ACCOUNT' has no apiKey capability (accounts.ci in argocd/install/values.yaml)"; exit 1; }
kubectl get namespace "$NS" >/dev/null || { echo "ERROR: namespace $NS not found"; exit 1; }
echo "    logged in as admin; user $ACCOUNT exists (apiKey)"

echo "==> 2/6 Previous token '$TOKEN_ID' of $ACCOUNT"
if jq -e --arg id "$TOKEN_ID" '.tokens[]? | select(.id == $id)' <<<"$account" >/dev/null; then
  argocd account delete-token --account "$ACCOUNT" "$TOKEN_ID"
  echo "    deleted - it stops working now"
else
  echo "    none"
fi

echo "==> 3/6 New token (expires in $EXPIRES)"
TOKEN="$(argocd account generate-token --account "$ACCOUNT" --id "$TOKEN_ID" --expires-in "$EXPIRES")"
[[ -n "$TOKEN" ]] || { echo "ERROR: ArgoCD returned no token"; exit 1; }
echo "    generated (not shown)"

echo "==> 4/6 Secret $NS/$SECRET"
# The value goes in through <(printf ...): never on the command line or in 'ps'.
kubectl create secret generic "$SECRET" --namespace "$NS" \
  --from-file=ARGOCD_CI_TOKEN=<(printf '%s' "$TOKEN") \
  --dry-run=client -o yaml \
| kubectl label --local -f - -o yaml app.kubernetes.io/part-of=gitops-galaxy \
| kubectl apply --server-side --force-conflicts -f -

echo "==> 5/6 Token check"
# ARGOCD_AUTH_TOKEN (environment, not an argument) overrides the admin login
# for this one call.
as="$(ARGOCD_AUTH_TOKEN="$TOKEN" argocd account get-user-info -o json | jq -r .username)"
unset TOKEN
[[ "$as" == "$ACCOUNT" ]] || { echo "ERROR: the new token belongs to '$as', expected '$ACCOUNT'"; exit 1; }
echo "    ArgoCD accepts the token as user '$as'"
argocd account get --account "$ACCOUNT"

echo "==> 6/6 Restart Jenkins (loads the credential argocd-ci-token)"
kubectl -n "$NS" rollout restart statefulset/jenkins
kubectl -n "$NS" rollout status statefulset/jenkins --timeout=5m

echo
echo "Done. Check: bash scripts/demo/jenkins-status.sh"
