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
#   cicd/jenkins-secrets        Jenkins admin password, Gitea read login, Gitea
#                               write token (pipeline commits), Slack webhook
#   cicd/dockerhub-push         Docker Hub login for Kaniko
#   database/galaxy-db-app-staging, galaxy-db-app-prod
#                               passwords of the staging/prod database roles
#                               (random, generated once, never overwritten)
#   argocd/repo-gitops-galaxy   ArgoCD's read-only login for the Gitea repository
#   argocd/image-updater-git    the Image Updater's Gitea login (write access) for
#                               its Git write-back commits
#   argocd/argocd-secret        password of the ArgoCD user "developer"
#                               (only a bcrypt hash is stored, added to the
#                               Secret the argo-cd chart created)
# Not here: cicd/jenkins-argocd-token, the token of the ArgoCD user "ci". ArgoCD
# generates it (nobody types it), so scripts/create-ci-token.sh makes it; this
# script only reports whether it exists.
#
# Secrets are kept OUT of Git and out of ArgoCD on purpose. ArgoCD prunes only
# resources it created itself (they carry its tracking annotation); Secrets
# made by this script do not, so no Application ever deletes or changes them.
#
# Needs the namespaces first: cicd, database (manifests/namespaces/) and argocd
# (scripts/install-argocd.sh). A missing namespace is skipped with a message -
# just run the script again once it exists. Safe to run again at any time.
#
# Rotation: change a value in secrets.env, run this script again, then:
#   kubectl -n cicd rollout restart statefulset/jenkins
# (ArgoCD notices a changed repository Secret by itself - no restart needed.
# A new developer password works at once; old developer sessions end.)
#
# Needs the argocd CLI (scripts/install-tools.sh) for the bcrypt hash.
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

required=(JENKINS_ADMIN_PASSWORD GITEA_USERNAME GITEA_TOKEN JENKINS_GIT_WRITE_TOKEN ARGOCD_REPO_USERNAME ARGOCD_REPO_TOKEN
          ARGOCD_DEVELOPER_PASSWORD IMAGE_UPDATER_GIT_USERNAME IMAGE_UPDATER_GIT_TOKEN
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
echo "==> cicd/jenkins-secrets (admin password, Gitea read + write tokens, Slack webhook)"
if has_namespace cicd; then
  kubectl create secret generic jenkins-secrets --namespace cicd \
    --from-file=JENKINS_ADMIN_PASSWORD=<(printf '%s' "$JENKINS_ADMIN_PASSWORD") \
    --from-file=GITEA_USERNAME=<(printf '%s' "$GITEA_USERNAME") \
    --from-file=GITEA_TOKEN=<(printf '%s' "$GITEA_TOKEN") \
    --from-file=JENKINS_GIT_WRITE_TOKEN=<(printf '%s' "$JENKINS_GIT_WRITE_TOKEN") \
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

# The ArgoCD token for Jenkins: only reported here (see the header).
if kubectl get secret jenkins-argocd-token --namespace cicd >/dev/null 2>&1; then
  echo "==> cicd/jenkins-argocd-token exists (ArgoCD user ci) - renew it with scripts/create-ci-token.sh"
else
  echo "==> cicd/jenkins-argocd-token MISSING - run scripts/create-ci-token.sh (needs ArgoCD + admin login)"
fi

# --- database -------------------------------------------------------------------------------
# Passwords for the staging and prod database roles (database/cluster-values.yaml).
# They are not in secrets.env: nobody types them, so the script generates a
# random one the FIRST time and never changes it afterwards (an existing
# Secret is kept). Type basic-auth with username + password is what
# CloudNativePG expects for a managed role. The label cnpg.io/reload makes the
# operator apply a changed password without a restart.
# (The dev login, Secret galaxy-db-app, is generated by the operator itself.)
echo "==> database/galaxy-db-app-staging, galaxy-db-app-prod (database role passwords)"
if has_namespace database; then
  for env in staging prod; do
    name="galaxy-db-app-$env"
    if kubectl get secret "$name" --namespace database >/dev/null 2>&1; then
      echo "    $name already exists - kept (password unchanged)"
      continue
    fi
    echo "    $name: created with a random password (login for database app_$env)"
    kubectl create secret generic "$name" --namespace database \
      --type=kubernetes.io/basic-auth \
      --from-file=username=<(printf '%s' "app_$env") \
      --from-file=password=<(openssl rand -hex 24) \
      --dry-run=client -o yaml \
    | kubectl label --local -f - -o yaml cnpg.io/reload=true app.kubernetes.io/part-of=gitops-galaxy \
    | apply
  done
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

  # Image Updater Git write-back (argocd/image-updater/app-dev.yaml:
  #   method: git:secret:argocd/image-updater-git).
  # The Image Updater reads "username" and "password" from this Secret. Its
  # OWN Gitea token (repository write, nothing else), separate from ArgoCD's
  # read-only token, so it can be revoked alone.
  echo "==> argocd/image-updater-git (Image Updater write access to $REPO_URL)"
  kubectl create secret generic image-updater-git --namespace argocd \
    --from-file=username=<(printf '%s' "$IMAGE_UPDATER_GIT_USERNAME") \
    --from-file=password=<(printf '%s' "$IMAGE_UPDATER_GIT_TOKEN") \
    --dry-run=client -o yaml \
  | kubectl label --local -f - -o yaml app.kubernetes.io/part-of=gitops-galaxy \
  | apply

  # Local ArgoCD user "developer" (declared in argocd/install/values.yaml,
  # accounts.developer). ArgoCD reads its password from argocd-secret:
  #   accounts.developer.password       bcrypt hash - never the plain password
  #   accounts.developer.passwordMtime  when it was set; sessions (tokens)
  #                                     issued before this time stop working
  # "argocd account bcrypt" reads the password from stdin (not from the
  # command line) and prints "Password: <hash>"; grep keeps only the hash.
  # The patch only adds these two keys; everything else in argocd-secret
  # (e.g. the server's signing key) stays as it is.
  echo "==> argocd/argocd-secret (password of the ArgoCD user 'developer')"
  if kubectl get secret argocd-secret --namespace argocd >/dev/null 2>&1; then
    command -v argocd >/dev/null || { echo "ERROR: argocd CLI not found - run scripts/install-tools.sh"; exit 1; }
    # shellcheck disable=SC2016  # the $ in the grep pattern is meant literally
    HASH="$(printf '%s\n' "$ARGOCD_DEVELOPER_PASSWORD" | argocd account bcrypt | grep -o '\$2[aby]\$.*' || true)"
    [[ -n "$HASH" ]] || { echo "ERROR: could not create the bcrypt hash"; exit 1; }
    kubectl patch secret argocd-secret --namespace argocd --type merge \
      --patch-file <(printf '{"stringData":{"accounts.developer.password":"%s","accounts.developer.passwordMtime":"%s"}}' \
                       "$HASH" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
  else
    echo "    SKIPPED: argocd-secret does not exist yet - run scripts/install-argocd.sh first"
  fi
fi

echo "Done. Values are stored only in the cluster - check with:"
echo "  kubectl get secrets -n cicd"
echo "  kubectl get secrets -n database"
echo "  kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=repository"
echo "  argocd repo list      # after argocd login: CONNECTION STATE must be Successful"
echo "  argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer"
