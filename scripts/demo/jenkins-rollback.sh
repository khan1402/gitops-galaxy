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
#   3. ROLLBACK, two commits by the pipeline (author jenkins-gitops-galaxy):
#      1/2 X.Y.Z into ignoreTags; the pipeline waits until the LIVE
#          ImageUpdater ignores X.Y.Z
#      2/2 both image tags back to the version the Image Updater itself would
#          choose (= the previous one)
#      ArgoCD deploys it; health check
#   4. the build ends FAILED (the version was bad) with "ROLLBACK SUCCEEDED"
#      2/2 makes no commit when main already has that version - the
#          text-sort edge case below; the log then says "2/2: no commit needed"
# Checks afterwards: both commits (author, order, which file each changed,
# content), no Image Updater commit to the tags after 1/2 (it agrees).
# Accepted exception, labelled EDGE CASE: X.Y.Z sorts before the previous
# version as text (1.0.10 < 1.0.9), the Image Updater writes the previous
# version itself after 1/2, so there is no 2/2 commit and exactly ONE tag
# commit by argocd-image-updater (docs/build-log.md, build #25). In both cases
# all further checks run: X.Y.Z
# in ignoreTags of the live ImageUpdater, app-dev Synced/Healthy on the
# previous version, the page shows it, spec.info says "rolled back", the X.Y.Z
# image on Docker Hub really has the broken start command.
#
# Takes about 6-9 minutes (build + rollout + 60 s progress deadline + rollback
# rollout). Progress lines are printed as it runs.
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

step "Git (Gitea main): rollback = 2 commits by the pipeline"
git fetch --quiet "$GIT_REPO_URL" main
run git --no-pager log -8 --format='%h  %<(22,trunc)%an  %s' FETCH_HEAD
IU_FILE_GIT=argocd/image-updater/app-dev.yaml
c1="$(git log -30 -F --grep="roll back app-dev 1/2 - ignore $broken (" --format=%H FETCH_HEAD | head -1)"
c2="$(git log -30 -F --grep="roll back app-dev 2/2 - image tags back ($broken failed)" --format=%H FETCH_HEAD | head -1)"
# Every commit that changed the tags after 1/2. Normal case: exactly one,
# the pipeline's 2/2. Text-sort edge case (e.g. 1.0.9 -> 1.0.10,
# docs/build-log.md, build #25): the Image Updater writes the SAME target
# first, so 2/2 has nothing to change and makes NO commit. Neither case stops
# the demo: the live ignoreTags, cluster, page and spec.info checks below
# always run.
if [[ -z "$c1" ]]; then
  check 1 "1/2 commit 'roll back app-dev 1/2 - ignore $broken' found on main"
  tag_commits=""
else
  echo "1/2: $(git log -1 --format='%h  %an  %s' "$c1")"
  verify "1/2 is by jenkins-gitops-galaxy" test "$(git log -1 --format=%an "$c1")" = "jenkins-gitops-galaxy"
  files1="$(git show --name-only --format= "$c1")"
  verify "1/2 changed ignoreTags ($IU_FILE_GIT) and NOT the tags" \
    bash -c 'grep -qx "$1" <<<"$3" && ! grep -qx "$2" <<<"$3"' _ "$IU_FILE_GIT" "$IMAGES_FILE" "$files1"
  c1_ignored="$(git show "$c1:$IU_FILE_GIT" \
    | python3 -c 'import sys, yaml; print(" ".join(yaml.safe_load(sys.stdin)["spec"]["applicationRefs"][0]["commonUpdateSettings"]["ignoreTags"] or []))')"
  echo "ignoreTags in 1/2: $c1_ignored"
  verify "1/2 puts $broken into ignoreTags" grep -qw -- "$broken" <<<"$c1_ignored"
  tag_commits="$(git log --format='%h %an' "$c1..FETCH_HEAD" -- "$IMAGES_FILE")"
fi
echo "tag commits after 1/2: ${tag_commits:-none}"
if [[ -n "$c2" ]]; then
  echo "2/2: $(git log -1 --format='%h  %an  %s' "$c2")"
  verify "2/2 is by jenkins-gitops-galaxy" test "$(git log -1 --format=%an "$c2")" = "jenkins-gitops-galaxy"
  if [[ -n "$c1" ]]; then
    verify "order: 1/2 (ignoreTags) comes before 2/2 (tags)" git merge-base --is-ancestor "$c1" "$c2"
  fi
  verify "normal case: the tags were set back ONLY by the pipeline's 2/2 commit (found: ${tag_commits:-none})" \
    test "$tag_commits" = "${c2:0:7} jenkins-gitops-galaxy"
elif [[ -n "$c1" && "$broken" < "$before" && "$(wc -l <<<"$tag_commits")" -eq 1 \
        && "$tag_commits" == *" argocd-image-updater" \
        && "$(git_image_versions "${tag_commits%% *}")" == "$before $before" ]]; then
  echo "EDGE CASE (text sort): $broken sorts before $before as text, so after 1/2 the Image Updater"
  echo "wrote $before itself (commit ${tag_commits%% *}); the pipeline's 2/2 had nothing to change."
  check 0 "edge case: no 2/2 commit, ONE tag commit after 1/2 by argocd-image-updater that sets $before"
  verify "the pipeline log says '2/2: no commit needed - main already has $before'" \
    grep -qF "2/2: no commit needed - main already has $before" <<<"$log"
else
  check 1 "tags set back by the pipeline's 2/2 commit, or (edge case) by ONE Image Updater commit to $before (2/2: none, tag commits: ${tag_commits:-none})"
fi
verify "values-dev-images.yaml on main is $before" test "$(git_image_versions)" = "$before $before"
verify "$broken is in ignoreTags of the live ImageUpdater" grep -qx -- "$broken" <<<"$(ignored_versions)"

step "Cluster and page"
# Not a one-shot read: right after a rollout the HPA has no metrics for the
# new pods yet, and ArgoCD reports it Progressing for up to 2 min
# (docs/build-log.md, Group 4) - wait up to 60 s, like the start check.
state="$(wait_synced_healthy app-dev)"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
verify "app-dev runs $before again: $(deployed_versions)" test "$(deployed_versions)" = "backend=$before frontend=$before"
page="$(page_versions "$APP_URL")"
echo "$APP_URL -> $page"
verify "page shows Frontend $before and Backend $before" grep -q "Frontend $before.*Backend $before" <<<"$page"
result_info="$(wait_pipeline_result "FAILED: $broken - rolled back to $before")"
echo "app-dev spec.info 'Pipeline result': $result_info"
verify "spec.info says '$broken - rolled back to $before'" test "$result_info" = "FAILED: $broken - rolled back to $before"

echo
echo "$broken is never built or deployed again: the next free version skips it."
echo "Note: Gitea main has new commits (pipeline + Image Updater) - run 'git pull' before your next commit."
finish
