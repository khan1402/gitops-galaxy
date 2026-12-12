#!/usr/bin/env bash
# create-secrets.sh - create or update the Kubernetes Secrets from a LOCAL file.
#
# Runs on the WSL laptop, with kubectl connected to the cluster:
#   bash scripts/create-secrets.sh
#
# Reads security/secrets/secrets.env (never committed). Values are never
# printed and never passed on the command line.
#
# Creates:
#   cicd/jenkins-secrets        Jenkins admin password, Gitea login, Slack webhook
#   cicd/dockerhub-push         Docker Hub login for Kaniko
#   argocd/repo-gitops-galaxy   ArgoCD's read-only login for the Gitea repository
#
# Secrets are kept OUT of Git and out of ArgoCD on purpose. ArgoCD prunes only
# resources it created itself (they carry its tracking annotation); Secrets
# made by this script do not, so no Application ever deletes or changes them.
#
# Needs the namespaces first: cicd (manifests/namespaces/) and argocd
# (scripts/install-argocd.sh). A missing namespace is skipped with a message -
# just run the script again once it exists. Safe to run again at any time.
#
# Rotation: change a value in secrets.env, run this script again, then:
#   kubectl -n cicd rollout restart statefulset/jenkins
# (ArgoCD notices a changed repository Secret by itself - no restart needed.)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${1:-$ROOT/security/secrets/secrets.env}"
REPO_URL="https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git"

[[ -f "$ENV_FILE" ]] || { echo "ERROR: $ENV_FILE not found - copy secrets.env.example first"; exit 1; }

if [[ "$(stat -c %a "$ENV_FILE")" != "600" ]]; then
  echo "WARNING: $ENV_FILE should only be readable by you: chmod 600 $ENV_FILE"
fi

# Load the values (set -a exports every variable the file defines).
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

required=(JENKINS_ADMIN_PASSWORD GITEA_USERNAME GITEA_TOKEN ARGOCD_REPO_USERNAME ARGOCD_REPO_TOKEN
          DOCKERHUB_USERNAME DOCKERHUB_TOKEN SLACK_WEBHOOK_URL)
for name in "${required[@]}"; do
  [[ -n "${!name:-}" ]] || { echo "ERROR: $name is empty in $ENV_FILE"; exit 1; }
done

# Every value goes in through <(printf ...): a temporary file descriptor, so
# it never shows up on the command line or in 'ps'.
# --server-side: no copy of the values in a last-applied-configuration annotation.
apply() { kubectl apply --server-side --force-conflicts -f -; }

# has_namespace <name>: true if the namespace exists; otherwise print why it is skipped.
has_namespace() {
  kubectl get namespace "$1" >/dev/null 2>&1 && return 0
  echo "    SKIPPED: namespace '$1' does not exist yet - run this script again after creating it"
  return 1
}

# --- cicd ---------------------------------------------------------------------------------
echo "==> cicd/jenkins-secrets (admin password, Gitea login, Slack webhook)"
if has_namespace cicd; then
  kubectl create secret generic jenkins-secrets --namespace cicd \
    --from-file=JENKINS_ADMIN_PASSWORD=<(printf '%s' "$JENKINS_ADMIN_PASSWORD") \
    --from-file=GITEA_USERNAME=<(printf '%s' "$GITEA_USERNAME") \
    --from-file=GITEA_TOKEN=<(printf '%s' "$GITEA_TOKEN") \
    --from-file=SLACK_WEBHOOK_URL=<(printf '%s' "$SLACK_WEBHOOK_URL") \
    --dry-run=client -o yaml | apply

  # Docker login file, the same format "docker login" writes.
  # Kaniko reads it from /kaniko/.docker/config.json.
  echo "==> cicd/dockerhub-push (Docker Hub login for Kaniko)"
  AUTH="$(printf '%s:%s' "$DOCKERHUB_USERNAME" "$DOCKERHUB_TOKEN" | base64 -w0)"
  kubectl create secret generic dockerhub-push --namespace cicd \
    --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson=<(printf '{"auths":{"https://index.docker.io/v1/":{"auth":"%s"}}}' "$AUTH") \
    --dry-run=client -o yaml | apply
fi

# --- argocd ---------------------------------------------------------------------------------
# ArgoCD finds repository logins by the label
#   argocd.argoproj.io/secret-type: repository
# and uses url / username / password from the Secret to clone the repo.
# The Gitea token has repository READ scope only: ArgoCD never writes to Git
# with it (the Image Updater gets its own write token later).
echo "==> argocd/repo-gitops-galaxy (ArgoCD read-only access to $REPO_URL)"
if has_namespace argocd; then
  kubectl create secret generic repo-gitops-galaxy --namespace argocd \
    --from-file=type=<(printf '%s' "git") \
    --from-file=url=<(printf '%s' "$REPO_URL") \
    --from-file=username=<(printf '%s' "$ARGOCD_REPO_USERNAME") \
    --from-file=password=<(printf '%s' "$ARGOCD_REPO_TOKEN") \
    --dry-run=client -o yaml \
  | kubectl label --local -f - -o yaml \
      argocd.argoproj.io/secret-type=repository \
      app.kubernetes.io/part-of=gitops-galaxy \
  | apply
fi

echo "Done. Values are stored only in the cluster - check with:"
echo "  kubectl get secrets -n cicd"
echo "  kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=repository"
echo "  argocd repo list      # after argocd login: CONNECTION STATE must be Successful"
