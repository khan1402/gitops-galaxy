#!/usr/bin/env bash
# argocd-prune-last.sh - review demo: prune + PruneLast (deletions run after the rollout).
#
# Runs on the WSL laptop, in this Git repository, with kubectl connected to
# the cluster and push access to Gitea (remote "origin"):
#   bash scripts/demo/argocd-prune-last.sh --push
#
# !! This script COMMITS AND PUSHES one change to main on Gitea: it switches
# !! pruneDemo.generation in charts/gitops-galaxy/values-dev.yaml ("a" <-> "b").
# !! Without --push it only explains what it would do. Run it again to switch back.
#
# Why a Git commit: in GitOps, a resource is pruned when it disappears from
# Git. The generation is part of a ConfigMap NAME
# (charts/gitops-galaxy/templates/prune-demo-configmap.yaml), so after the
# commit the desired state has:
#   + ConfigMap gitops-galaxy-prune-demo-<new>   (created)
#   ~ Deployment gitops-galaxy-frontend          (new pods load the new ConfigMap)
#   - ConfigMap gitops-galaxy-prune-demo-<old>   (no longer in Git -> pruned)
# The script watches all three once per second and proves the order:
# the old ConfigMap is deleted only AFTER the new frontend pods are rolled out
# (sync option PruneLast=true in argocd/apps/app-dev.yaml). Without PruneLast,
# ArgoCD would prune it at the start of the sync, while old pods still use it.
# Finishes in about 30-50 s (mostly the rollout of 2 frontend pods).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq git

NS="app-dev"
APP="app-dev"
DEPLOY=gitops-galaxy-frontend
VALUES=charts/gitops-galaxy/values-dev.yaml
TIMEOUT=50

cd "$ROOT"
old="$(awk '/^pruneDemo:/ {f = 1} f && /^  generation:/ {gsub(/[" ]/, "", $2); print $2; exit}' "$VALUES")"
case "$old" in a) new=b ;; b) new=a ;; *) echo "ERROR: pruneDemo.generation in $VALUES must be \"a\" or \"b\" (found '$old')"; exit 1 ;; esac
OLD_CM="gitops-galaxy-prune-demo-$old"
NEW_CM="gitops-galaxy-prune-demo-$new"

if [[ "${1:-}" != "--push" ]]; then
  echo "This demo commits and pushes one change to main on Gitea:"
  echo "  $VALUES: pruneDemo.generation \"$old\" -> \"$new\""
  echo "Run it with:  bash scripts/demo/argocd-prune-last.sh --push"
  exit 2
fi

step "Preconditions"
branch="$(git rev-parse --abbrev-ref HEAD)"
verify "on branch main ($branch)" test "$branch" = "main"
verify "$VALUES has no uncommitted changes" git diff --quiet HEAD -- "$VALUES"
git fetch --quiet origin main
verify "local main is the same commit as origin/main (push will not be rejected)" \
  test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)"
state="$(wait_synced_healthy "$APP")"
verify "$APP is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi
run kubectl get configmaps -n "$NS" -l gitops-galaxy/prune-demo=true
run kubectl get deployment "$DEPLOY" -n "$NS"

step "Change in Git: generation \"$old\" -> \"$new\" (commit + push to Gitea)"
sed -i "/^pruneDemo:/,/^[^ ]/ s/^  generation: \"$old\"/  generation: \"$new\"/" "$VALUES"
run git --no-pager diff -- "$VALUES"
# [skip ci]: a values change needs no new image - the Jenkins loop guard skips it.
git commit --quiet -m "demo: prune-demo generation $old -> $new [skip ci]" -- "$VALUES"
run git push --quiet origin main
# Ask ArgoCD to look at Git now instead of waiting up to 30 s for the next poll.
run kubectl annotate application "$APP" -n argocd argocd.argoproj.io/refresh=normal --overwrite
T0=$SECONDS

step "Watching the sync (once per second, max $TIMEOUT s)"
# Per second: does the new ConfigMap exist, is the frontend rollout to pods
# that use it complete, does the old ConfigMap still exist?
t_new="" t_rollout="" t_pruned=""
for ((i = 0; i < TIMEOUT; i++)); do
  live="$(kubectl get deployment,configmap -n "$NS" -o json)"
  read -r has_new has_old rolled <<<"$(jq -r --arg new "$NEW_CM" --arg old "$OLD_CM" --arg d "$DEPLOY" '
    [.items[] | select(.kind == "ConfigMap") | .metadata.name] as $cms
    | (.items[] | select(.kind == "Deployment" and .metadata.name == $d)) as $dep
    | ([$dep.spec.template.spec.containers[0].envFrom[]?.configMapRef.name] | index($new) != null) as $uses_new
    | ($dep.status.observedGeneration == $dep.metadata.generation
       and $dep.status.updatedReplicas == $dep.spec.replicas
       and $dep.status.readyReplicas == $dep.spec.replicas
       and $dep.status.availableReplicas == $dep.spec.replicas
       and ($dep.status.replicas // 0) == $dep.spec.replicas) as $done
    | "\($cms | index($new) != null) \($cms | index($old) != null) \($uses_new and $done)"' <<<"$live")"
  now=$((SECONDS - T0))
  [[ -z "$t_new" && "$has_new" == "true" ]] && t_new=$now
  [[ -z "$t_rollout" && "$rolled" == "true" ]] && t_rollout=$now
  [[ -z "$t_pruned" && "$has_old" == "false" ]] && t_pruned=$now
  printf '  %2d s  new %-28s %-8s  rollout done: %-5s  old %-28s %s\n' "$now" \
    "$NEW_CM" "$([[ $has_new == true ]] && echo exists || echo -)" "$rolled" \
    "$OLD_CM" "$([[ $has_old == true ]] && echo exists || echo PRUNED)"
  [[ -n "$t_pruned" ]] && break
  sleep 1
done

step "Order of events (seconds after the push)"
echo "  ${t_new:-never}  s  new ConfigMap $NEW_CM created"
echo "  ${t_rollout:-never}  s  frontend rollout to the new ConfigMap complete"
echo "  ${t_pruned:-never}  s  old ConfigMap $OLD_CM pruned"
verify "new ConfigMap was created" test -n "$t_new"
verify "old ConfigMap was pruned (removed from Git -> deleted)" test -n "$t_pruned"
after_rollout() { [[ -n "$t_rollout" && -n "$t_pruned" && "$t_pruned" -ge "$t_rollout" ]]; }
verify "prune happened AFTER the rollout completed (PruneLast)" after_rollout

step "ArgoCD's sync result (operation of the new commit)"
run kubectl get application "$APP" -n argocd \
  -o jsonpath='{.status.operationState.phase}  revision={.status.operationState.syncResult.revision}{"\n"}'
kubectl get application "$APP" -n argocd -o json | jq -r '.status.operationState.syncResult.resources[]?
  | "  \(.kind)/\(.name)  \(.status // .hookPhase)  \(.message // "")"'

finish
