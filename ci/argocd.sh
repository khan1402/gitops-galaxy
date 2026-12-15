#!/usr/bin/env bash
# argocd.sh - the pipeline's ArgoCD steps, with the argocd CLI and the scoped "ci" token.
#
# Runs in the build pod's "argocd" container (image quay.io/argoproj/argocd,
# the same version as the ArgoCD server), in the workspace:
#   bash ci/argocd.sh whoami                           check the token: logged in as "ci"
#   bash ci/argocd.sh refresh <app>                    ask ArgoCD to read Git now
#   bash ci/argocd.sh deploy <app> <version> <sec>     refresh, sync, wait until <version> runs
#   bash ci/argocd.sh wait-info <app> <name> <value> <sec>
#                                                      wait until spec.info shows the value
# Environment (Jenkinsfile):
#   ARGOCD_SERVER       argocd-server.argocd.svc.cluster.local:80 (inside the cluster)
#   ARGOCD_OPTS         --plaintext --grpc-web (argocd-server serves plain HTTP)
#   ARGOCD_AUTH_TOKEN   the ci token (Jenkins credential "argocd-ci-token")
#   IMAGE_REPO_PREFIX   zeek14/galaxy - which images count as "the app"
#   JQ                  path of jq (downloaded in stage "Prepare"; the argocd image has none)
#
# What "ci" may do (ArgoCD RBAC, argocd/install/values.yaml): get + sync on
# the gitops-galaxy applications, get on bootstrap/root. A refresh is a "get",
# stopping a running sync (terminate-op) is a "sync" (checked in the v3.6.6 source).
# Nothing here creates, edits or deletes an Application: they change only
# through Git (ci/gitops.sh record).
set -euo pipefail

: "${ARGOCD_SERVER:?}" "${IMAGE_REPO_PREFIX:?}"
JQ="${JQ:-jq}"
[[ -n "${ARGOCD_AUTH_TOKEN:-}" ]] || {
  echo "ERROR: the ArgoCD token is empty. Run scripts/create-ci-token.sh (WSL laptop) - it stores"
  echo "       the token in cicd/jenkins-argocd-token and restarts Jenkins, which loads it."
  exit 1
}

whoami() {
  argocd account get-user-info
  [[ "$(argocd account get-user-info -o json | "$JQ" -r .username)" == "ci" ]] \
    || { echo "ERROR: the token does not belong to the ArgoCD user ci"; return 1; }
}

refresh() { argocd app get "$1" --refresh >/dev/null && echo "refresh requested: $1"; }

# deploy <app> <version> <seconds>
#   1. refresh: ArgoCD reads Git now, so status.sync.revision = newest main.
#   2. An operation for an OLDER commit that is still running - e.g. ArgoCD's
#      automated sync retrying a broken version (syncPolicy.retry) - is
#      stopped (terminate-op), otherwise the new sync would be refused.
#   3. sync: "argocd app sync --async" starts the sync to the newest commit.
#      If ArgoCD's automated sync already started one for that commit, that
#      one is used - same commit, same result.
#   4. watch every 5 s until one of:
#      PASS  sync Synced, sync operation Succeeded (incl. the PostSync release
#            check of the chart), both Deployments Healthy, and the pods run
#            ONLY images <prefix>-*:<version>
#      FAIL  a Deployment is Degraded (no progress for progressDeadlineSeconds
#            = 60 s, e.g. a crashing container), or the sync operation Failed,
#            or the time is up. Failures are only counted after GRACE seconds:
#            a Deployment or operation that failed BEFORE this sync (the
#            broken version, during a rollback) needs a moment to show the
#            new rollout.
GRACE="${DEPLOY_GRACE_SECONDS:-20}"
POLL="${DEPLOY_POLL_SECONDS:-5}"
deploy() {
  local app="$1" version="$2" timeout="$3" start=$SECONDS out json target running oprev
  json="$(argocd app get "$app" --refresh -o json)"
  target="$("$JQ" -r '.status.sync.revision' <<<"$json")"
  running="$("$JQ" -r '.status.operationState.phase // "none"' <<<"$json")"
  oprev="$("$JQ" -r '.status.operationState.operation.sync.revision // ""' <<<"$json")"
  echo "newest commit of main (ArgoCD): ${target:0:7}; current operation: $running ${oprev:0:7}"
  if [[ "$running" == "Running" && -n "$oprev" && "$oprev" != "$target" ]]; then
    echo "an operation for the older commit ${oprev:0:7} is still running (or retrying) - stopping it"
    argocd app terminate-op "$app"
    for _ in $(seq 1 15); do
      sleep 2
      [[ "$(argocd app get "$app" -o json | "$JQ" -r '.status.operationState.phase // "none"')" != "Running" ]] && break
    done
  fi
  echo "argocd app sync $app --async"
  if ! out="$(argocd app sync "$app" --async 2>&1)"; then
    if grep -q "another operation is already in progress" <<<"$out"; then
      echo "  ArgoCD's automated sync already started for this commit - watching that operation"
    else
      echo "$out"; return 1
    fi
  fi
  local sync health phase same_rev deps images
  while true; do
    sleep "$POLL"
    json="$(argocd app get "$app" -o json)"
    # One line of facts, computed by jq, separated by "|" (a field may be empty):
    #   sync|health|opPhase|opRevision==syncRevision|deploymentHealths|appImages
    # shellcheck disable=SC2016  # $p is a jq variable, not a shell variable
    IFS='|' read -r sync health phase same_rev deps images <<<"$("$JQ" -r --arg p "$IMAGE_REPO_PREFIX-" '
      [ .status.sync.status, .status.health.status,
        (.status.operationState.phase // "none"),
        ((.status.operationState.syncResult.revision // "") == .status.sync.revision),
        ([.status.resources[]? | select(.kind == "Deployment") | "\(.name | sub("^gitops-galaxy-"; ""))=\(.health.status // "?")"] | join(",")),
        ([.status.summary.images[]? | select(startswith($p)) | sub("^.*:"; "")] | unique | join(","))
      ] | map(tostring) | join("|")' <<<"$json")"
    printf '  %3d s  sync=%s health=%s operation=%s deployments=%s images=%s\n' \
      $((SECONDS - start)) "$sync" "$health" "$phase" "$deps" "${images:-none}"
    if [[ "$sync" == "Synced" && "$phase" == "Succeeded" && "$same_rev" == "true" \
          && "$deps" != *Progressing* && "$deps" != *Degraded* && "$deps" != *Missing* && "$images" == "$version" ]]; then
      echo "PASS: $app is Synced, both Deployments Healthy, pods run only $version ($((SECONDS - start)) s)"
      argocd app get "$app" -o tree || true
      return 0
    fi
    if (( SECONDS - start >= GRACE )); then
      if [[ "$deps" == *Degraded* ]]; then
        echo "FAIL: a Deployment is Degraded:"
        "$JQ" -r '.status.resources[]? | select(.kind == "Deployment" and .health.status == "Degraded") | "  \(.name): \(.health.message // "")"' <<<"$json"
        break
      fi
      if [[ "$phase" == "Failed" || "$phase" == "Error" ]] && [[ "$same_rev" == "true" ]]; then
        echo "FAIL: sync operation $phase: $("$JQ" -r '.status.operationState.message // ""' <<<"$json")"
        break
      fi
    fi
    if (( SECONDS - start >= timeout )); then
      echo "FAIL: $app did not reach version $version within $timeout s"
      break
    fi
  done
  argocd app get "$app" -o tree || true
  return 1
}

# wait-info <app> <name> <value> <seconds>: the Application resource itself
# shows what the pipeline wrote to Git (root app synced argocd/apps/).
wait_info() {
  local app="$1" name="$2" value="${3//[\"\\]/}" timeout="$4" start=$SECONDS now
  while true; do
    # shellcheck disable=SC2016  # $n is a jq variable, not a shell variable
    now="$(argocd app get "$app" -o json | "$JQ" -r --arg n "$name" '.spec.info[]? | select(.name == $n) | .value')"
    if [[ "$now" == "$value" ]]; then
      echo "  $((SECONDS - start)) s  $app spec.info \"$name\" = \"$now\" - done"
      return 0
    fi
    echo "  $((SECONDS - start)) s  $app spec.info \"$name\" = \"$now\" - waiting for the root app to sync"
    (( SECONDS - start >= timeout )) && { echo "TIMEOUT after $timeout s"; return 1; }
    sleep 5
  done
}

cmd="${1:-}"; shift || true
case "$cmd" in
  whoami)    whoami ;;
  refresh)   refresh "${1:?app}" ;;
  deploy)    deploy "${1:?app}" "${2:?version}" "${3:?seconds}" ;;
  wait-info) wait_info "${1:?app}" "${2:?name}" "${3:?value}" "${4:?seconds}" ;;
  *) echo "usage: argocd.sh whoami|refresh <app>|deploy <app> <version> <sec>|wait-info <app> <name> <value> <sec>"; exit 2 ;;
esac
