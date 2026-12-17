#!/usr/bin/env bash
# argocd-rbac.sh - review demo: ArgoCD RBAC - who may do what (least privilege).
#
# Runs on the WSL laptop, with the argocd CLI and kubectl connected to the cluster:
#   bash scripts/demo/argocd-rbac.sh
# Offline (no cluster), against a policy file - used by scripts/validate.sh:
#   bash scripts/demo/argocd-rbac.sh --policy-file <rendered argocd-rbac-cm.yaml>
#
# Reads the live policy (ConfigMap argocd-rbac-cm, from argocd/install/values.yaml)
# and asks ArgoCD's own policy engine, for each user and action, "allowed?":
#   argocd admin settings rbac can <user> <action> <resource> <project>/<app>
# No login and no change in the cluster: the answers come from the same code
# argocd-server uses to allow or deny a request.
#
# Users:
#   admin      built-in, role:admin - everything (only for setup)
#   developer  role:gitops-galaxy-readonly - read-only on the gitops-galaxy project
#   image-updater  role:image-updater - get + update on gitops-galaxy/app-dev only
#              (API-key account; no token exists - Image Updater v1.x uses the
#              Kubernetes API, see argocd/install/values.yaml)
#   ci         role:ci - the Jenkins pipeline: get + sync on the gitops-galaxy
#              project, get on bootstrap/root (refresh after a pipeline commit)
#              and image-updater/image-updater (rollback: read the live
#              ImageUpdater), get on the AppProjects gitops-galaxy, bootstrap and
#              image-updater ("argocd app get" reads the app's project too);
#              token made by scripts/create-ci-token.sh
#   guest      any user without a rule - policy.default is empty, so: nothing
# Finishes in a few seconds.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need argocd

if [[ "${1:-}" == "--policy-file" ]]; then
  [[ -f "${2:-}" ]] || { echo "ERROR: policy file '${2:-}' not found"; exit 1; }
  SOURCE=(--policy-file "$2")
  echo "Policy from file: $2"
else
  need kubectl jq
  SOURCE=(--namespace argocd)
  step "The configuration (live, namespace argocd)"
  echo "Local accounts (argocd-cm):"
  kubectl get configmap argocd-cm -n argocd -o json \
    | jq -r '.data | to_entries[] | select(.key | test("^accounts\\.|^admin\\.enabled$")) | "  \(.key): \(.value)"'
  echo "Policy (argocd-rbac-cm):"
  kubectl get configmap argocd-rbac-cm -n argocd -o json \
    | jq -r '"  policy.default: \"\(.data["policy.default"] // "")\"", (.data["policy.csv"] // "" | split("\n")[] | select(length > 0) | "  \(.)")'
fi

# can <expected yes|no> <user> <action> <resource> <object>
can() {
  local want="$1" user="$2" action="$3" resource="$4" object="$5" out got label desc
  # The command prints "Yes" or "No". Anything else (no cluster connection,
  # unknown resource name, ...) is an ERROR - never counted as "denied".
  out="$(argocd admin settings rbac can "$user" "$action" "$resource" "$object" "${SOURCE[@]}" 2>&1 || true)"
  case "$(tail -n 1 <<<"$out")" in
    Yes) got=yes; label=ALLOWED ;;
    No)  got=no;  label=DENIED ;;
    *)   got=error; label="ERROR: $out" ;;
  esac
  desc="$(printf '%-13s %-7s %-12s %-28s -> %s' "$user" "$action" "$resource" "$object" "$label")"
  if [[ "$got" == "$want" ]]; then check 0 "$desc"; else check 1 "$desc (expected $want)"; fi
}

step "developer: read-only on project gitops-galaxy"
can yes developer get      applications gitops-galaxy/app-dev
can yes developer get      logs         gitops-galaxy/app-dev
can yes developer get      projects     gitops-galaxy
can no  developer sync     applications gitops-galaxy/app-dev
can no  developer update   applications gitops-galaxy/app-dev
can no  developer delete   applications gitops-galaxy/app-dev
can no  developer create   applications gitops-galaxy/new-app
can no  developer create   exec         gitops-galaxy/app-dev
can no  developer update   projects     gitops-galaxy
can yes developer get      applications gitops-galaxy/app-staging
can yes developer get      applications gitops-galaxy/app-prod
can no  developer sync     applications gitops-galaxy/app-prod

step "developer: nothing outside project gitops-galaxy"
can no  developer get      applications platform/database
can no  developer get      applications cicd/jenkins
can no  developer get      applications bootstrap/root
can no  developer get      applications secrets/vault
can no  developer get      clusters     https://kubernetes.default.svc
can no  developer get      repositories https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git

step "image-updater: get + update on app-dev only, nothing else"
can yes image-updater get    applications gitops-galaxy/app-dev
can yes image-updater update applications gitops-galaxy/app-dev
can no  image-updater update applications gitops-galaxy/app-staging
can no  image-updater update applications gitops-galaxy/app-prod
can no  image-updater get    applications gitops-galaxy/app-prod
can no  image-updater sync   applications gitops-galaxy/app-dev
can no  image-updater delete applications gitops-galaxy/app-dev
can no  image-updater create applications gitops-galaxy/new-app
can no  image-updater get    applications platform/database
can no  image-updater get    applications secrets/vault
can no  image-updater update applications image-updater/image-updater
can no  image-updater update projects     gitops-galaxy

step "ci (Jenkins): get + sync on project gitops-galaxy, get on bootstrap/root + image-updater/image-updater, read 3 AppProjects - nothing else"
can yes ci            get    applications gitops-galaxy/app-dev
can yes ci            sync   applications gitops-galaxy/app-dev
can yes ci            get    applications gitops-galaxy/app-staging
can yes ci            sync   applications gitops-galaxy/app-staging
can yes ci            get    applications gitops-galaxy/app-prod
can yes ci            sync   applications gitops-galaxy/app-prod
can no  ci            update applications gitops-galaxy/app-prod
can no  ci            delete applications gitops-galaxy/app-prod
can yes ci            get    applications bootstrap/root
can no  ci            sync   applications bootstrap/root
can no  ci            update applications gitops-galaxy/app-dev
can no  ci            create applications gitops-galaxy/new-app
can no  ci            delete applications gitops-galaxy/app-dev
can no  ci            override applications gitops-galaxy/app-dev
can no  ci            get    applications platform/database
can yes ci            get    applications image-updater/image-updater
can no  ci            sync   applications image-updater/image-updater
can no  ci            update applications image-updater/image-updater
can no  ci            delete applications image-updater/image-updater
can no  ci            override applications image-updater/image-updater
can no  ci            get    applications image-updater/other-app
can no  ci            get    applications cicd/jenkins
can no  ci            get    applications secrets/vault
can no  ci            get    applications secrets/external-secrets
can no  ci            create exec        gitops-galaxy/app-dev
can yes ci            get    projects     gitops-galaxy
can yes ci            get    projects     bootstrap
can yes ci            get    projects     image-updater
can no  ci            update projects     image-updater
can no  ci            get    projects     default
can no  ci            get    projects     platform
can no  ci            get    projects     secrets
can no  ci            update projects     gitops-galaxy
can no  ci            delete projects     bootstrap
can no  ci            create projects     new-project
can no  ci            get    repositories https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git

step "admin: everything (built-in role:admin, kept for setup only)"
can yes admin     sync     applications platform/database
can yes admin     sync     applications secrets/vault
can yes admin     delete   applications gitops-galaxy/app-dev
can yes admin     update   projects     gitops-galaxy

step "guest (no rule): policy.default is empty -> no access"
can no  guest     get      applications gitops-galaxy/app-dev
can no  guest     get      projects     gitops-galaxy

finish
