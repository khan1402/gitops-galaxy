#!/usr/bin/env bash
# argocd-status.sh - review demo: ArgoCD is installed, reachable and manages everything.
#
# Runs on the WSL laptop (kubectl connected to the cluster). Read-only, except
# one refresh request to ArgoCD if a brand-new commit is not fetched yet:
#   argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer
#   bash scripts/demo/argocd-status.sh
# Run it as developer: "argocd app list" must then show only Applications of
# project gitops-galaxy (the RBAC limit is checked). As admin it shows all
# Applications and the script prints a note instead of that check.
#
# Shows and checks:
#   - the web UI answers through the Ingress
#   - every ArgoCD component (Deployments + the controller StatefulSet) is ready
#   - the argocd CLI is logged in and lists the Applications; as developer
#     only those of project gitops-galaxy
#   - every Application is Synced and Healthy (kubectl sees all of them)
#   - ArgoCD can read the Gitea repository: app-dev is synced to the newest
#     commit of main, and no Application reports a ComparisonError. Right
#     after a push ArgoCD may not have polled Gitea yet: the script then
#     requests a refresh of app-dev and waits up to 40 s for it
# Finishes in a few seconds (up to ~45 s right after a push).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl argocd curl jq git

NS=argocd
UI="http://argocd.192.168.0.122.nip.io"
REPO="https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git"
APPS=(cluster-base cnpg-operator vault external-secrets database app-dev app-staging app-prod jenkins image-updater)
REFRESH_WAIT=40     # max seconds to wait for ArgoCD to fetch a brand-new commit

step "Web UI through the Ingress: $UI"
code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$UI/" || true)"
title="$(curl -s -m 5 "$UI/" | grep -o '<title>[^<]*</title>' || true)"
echo "HTTP $code  $title"
verify "UI answers with HTTP 200" test "$code" = "200"

step "ArgoCD components (namespace $NS)"
run kubectl get deployments,statefulsets -n "$NS"
verify "all ArgoCD Deployments are Available" \
  kubectl wait deployment --all -n "$NS" --for=condition=Available --timeout=5s
ready="$(kubectl get statefulset argocd-application-controller -n "$NS" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' || true)"
verify "application controller StatefulSet ready ($ready)" test "$ready" = "1/1"
run kubectl get pods -n "$NS"

step "argocd CLI"
user="$(argocd account get-user-info -o json 2>/dev/null | jq -r 'select(.loggedIn) | .username' || true)"
if [[ -n "$user" ]]; then
  echo "Logged in as: $user"
  run argocd app list
  check 0 "argocd CLI logged in as '$user' and lists Applications"
  if [[ "$user" == "developer" ]]; then
    # RBAC limit: developer may only see Applications of project gitops-galaxy.
    projects="$(argocd app list -o json | jq -r '[.[].spec.project] | unique | join(",")')"
    verify "developer sees only project gitops-galaxy (projects listed: '${projects:-none}')" \
      test "$projects" = "gitops-galaxy"
  else
    echo "NOTE: logged in as '$user', who sees every Application. For the review, log in"
    echo "      as developer to show the RBAC limit (only project gitops-galaxy):"
    echo "        argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer"
    echo "      (the RBAC check is skipped for '$user')"
  fi
else
  echo "Not logged in. Run first:"
  echo "  argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer"
  check 1 "argocd CLI logged in"
fi

step "Every Application: sync status and health (kubectl sees all of them)"
run kubectl get applications -n "$NS" \
  -o custom-columns='NAME:.metadata.name,PROJECT:.spec.project,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision'
# wait_synced_healthy: returns at once for a healthy app; an app that is
# briefly Progressing (e.g. app-dev's HPA right after a rollout) gets 60 s.
for app in root "${APPS[@]}"; do
  state="$(wait_synced_healthy "$app")"
  verify "$app is Synced/Healthy (${state:-missing})" test "$state" = "Synced/Healthy"
done
apps_json="$(kubectl get applications -n "$NS" -o json)"

step "Repository access: ArgoCD reads Gitea"
errors="$(jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type | test("Error")) | "\($n): \(.type): \(.message)"' <<<"$apps_json")"
[[ -n "$errors" ]] && echo "$errors"
verify "no Application reports a ComparisonError or other error" test -z "$errors"
synced="$(jq -r '.items[] | select(.metadata.name == "app-dev") | .status.sync.revision' <<<"$apps_json")"
latest="$(timeout 10 git ls-remote "$REPO" refs/heads/main 2>/dev/null | cut -f1 || true)"
echo "app-dev synced to : ${synced:-none}"
echo "main on Gitea     : ${latest:-unknown (git ls-remote failed - check your Gitea login)}"
# Right after a push, ArgoCD may not have polled Gitea yet (every ~30 s).
# Then ask it to look now (refresh) and wait for it, instead of failing.
if [[ -n "$latest" && "$synced" != "$latest" ]]; then
  echo "Revisions differ: a new commit that ArgoCD has not fetched yet. Asking for a refresh:"
  run kubectl annotate application app-dev -n "$NS" argocd.argoproj.io/refresh=normal --overwrite
  for ((i = 1; i <= REFRESH_WAIT; i++)); do
    sleep 1
    state="$(kubectl get application app-dev -n "$NS" -o jsonpath='{.status.sync.revision} {.status.sync.status}')"
    synced="${state%% *}"
    printf '  %2d s  app-dev revision %s  %s\n' "$i" "${synced:0:7}" "${state##* }"
    [[ "$state" == "$latest Synced" ]] && break
  done
  echo "app-dev synced to : $synced"
fi
same_commit() { [[ -n "$1" && "$1" == "$2" ]]; }
verify "app-dev runs the newest commit of main" same_commit "$latest" "$synced"

finish
