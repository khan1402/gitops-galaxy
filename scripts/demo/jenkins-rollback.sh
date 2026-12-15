#!/usr/bin/env bash
# jenkins-rollback.sh - review demo: a broken version is detected and rolled back automatically.
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-rollback.sh
#
# Starts the pipeline with DEMO_BROKEN=true. The pipeline builds and tests as
# usual, then publishes version X.Y.Z with a start command that exits at once
# (crane mutate --cmd; the app code is not changed). Then:
#   1. the Image Updater deploys X.Y.Z through Git, ArgoCD syncs it
#   2. the new pods crash; the Deployments stay on the old pods (maxUnavailable
#      0, users keep a working page) and become Degraded after 60 s
#      (progressDeadlineSeconds) - the pipeline DETECTS the failure
#   3. ROLLBACK: the pipeline commits X.Y.Z into ignoreTags; the Image Updater
#      writes the previous version back to Git; ArgoCD deploys it; health check
#   4. the build ends FAILED (the version was bad) with "ROLLBACK SUCCEEDED"
# Checks afterwards: X.Y.Z in ignoreTags (Git and the live ImageUpdater),
# values-dev-images.yaml back on the previous version, app-dev Synced/Healthy
# on it, the page shows it, spec.info says "rolled back", the X.Y.Z image on
# Docker Hub really has the broken start command.
#
# Takes about 6-9 minutes (build + rollout + 60 s progress deadline + Image
# Updater + rollback rollout). Progress lines are printed as it runs.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
# shellcheck source=jenkins-lib.sh
. "$(dirname "$0")/jenkins-lib.sh"
need kubectl jq crane git curl
cd "$ROOT"
jenkins_login

BUILD_TIMEOUT=1080    # 18 min

step "Starting point"
state="$(wait_synced_healthy app-dev)"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
before="$(dev_version)"
echo "app-dev runs     : $(deployed_versions)"
echo "Git (Gitea main) : $(git_image_versions)"
echo "Page             : $(page_versions "$APP_URL")"
echo "ignoreTags now   : $(ignored_versions | xargs)"
last="$(last_build_number)"
building="$(build_info "$last" 2>/dev/null | jq -r '.building' || echo false)"
verify "no pipeline is running now (last build #$last)" test "$building" != "true"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi

step "Start the pipeline with DEMO_BROKEN=true"
n="$(trigger_build DEMO_BROKEN=true)"
check 0 "build #$n started: $JENKINS_URL$JOB_PATH/$n/console"

step "Pipeline progress (build #$n, max $((BUILD_TIMEOUT / 60)) min)"
result="$(follow_build "$n" "$BUILD_TIMEOUT")"
info="$(build_info "$n")"
broken="$(jq -r '.displayName' <<<"$info" | awk '{print $2}')"
echo "Build $(jq -r '.displayName' <<<"$info"): $result"
echo "Description: $(jq -r '.description // ""' <<<"$info")"
verify "build #$n result FAILURE - the bad version is reported (got $result)" test "$result" = "FAILURE"
log="$(console "$n" || true)"
verify "the pipeline detected the failure (Rollback stage ran)" grep -q '>>> \[Rollback\] ' <<<"$log"
verify "the pipeline logged 'ROLLBACK SUCCEEDED'" grep -q 'ROLLBACK SUCCEEDED' <<<"$log"
grep -E '>>> \[Rollback\]' <<<"$log" | sed -E 's/^.*(>>> )/  \1/' || true
is_semver "$broken" || { check 1 "broken version from the build name ('$broken')"; finish; }

step "The broken image $broken (Docker Hub)"
cmd="$(crane config "$DOCKERHUB_REPO_PREFIX-backend:$broken" | jq -c '.config.Cmd')"
echo "start command of $DOCKERHUB_REPO_PREFIX-backend:$broken: $cmd"
verify "$broken was made to exit at start (DEMO_BROKEN in its command)" grep -q DEMO_BROKEN <<<"$cmd"

step "Git (Gitea main): rollback through ignoreTags"
git fetch --quiet "$GIT_REPO_URL" main
run git --no-pager log -6 --format='%h  %<(22,trunc)%an  %s' FETCH_HEAD
git_ignored="$(git show FETCH_HEAD:argocd/image-updater/app-dev.yaml \
  | python3 -c 'import sys, yaml; print(" ".join(yaml.safe_load(sys.stdin)["spec"]["applicationRefs"][0]["commonUpdateSettings"]["ignoreTags"] or []))')"
echo "ignoreTags in Git     : $git_ignored"
verify "$broken is in ignoreTags in Git" grep -qw -- "$broken" <<<"$git_ignored"
verify "$broken is in ignoreTags of the live ImageUpdater" grep -qx -- "$broken" <<<"$(ignored_versions)"
verify "values-dev-images.yaml on main is back on $before" test "$(git_image_versions)" = "$before $before"

step "Cluster and page"
state="$(kubectl get application app-dev -n argocd -o jsonpath='{.status.sync.status}/{.status.health.status}')"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
verify "app-dev runs $before again: $(deployed_versions)" test "$(deployed_versions)" = "backend=$before frontend=$before"
page="$(page_versions "$APP_URL")"
echo "$APP_URL -> $page"
verify "page shows Frontend $before and Backend $before" grep -q "Frontend $before.*Backend $before" <<<"$page"
result_info="$(kubectl get application app-dev -n argocd -o jsonpath='{.spec.info[?(@.name=="Pipeline result")].value}')"
echo "app-dev spec.info 'Pipeline result': $result_info"
verify "spec.info says '$broken - rolled back to $before'" test "$result_info" = "FAILED: $broken - rolled back to $before"

echo
echo "$broken is never built or deployed again: the next free version skips it."
echo "Note: Gitea main has new commits (pipeline + Image Updater) - run 'git pull' before your next commit."
finish
