#!/usr/bin/env bash
# jenkins-run.sh - review demo: the full GitOps pipeline for a good build.
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-run.sh             start the job by API ("Build with Parameters")
#   bash scripts/demo/jenkins-run.sh --commit    push an EMPTY commit to main on Gitea and let
#                                                SCM polling start the build ("code change
#                                                triggers pipeline"; no file is changed)
#
# Shows and checks, end to end:
#   - the build: test -> build -> scan -> publish X.Y.Z -> Image Updater commit ->
#     ArgoCD sync -> health check -> result recorded in the Application
#   - result SUCCESS; Docker Hub has both images X.Y.Z
#   - info (not a check): both tags in ONE Image Updater commit (Publish tags
#     both images about 1 s apart)
#   - Git: values-dev-images.yaml has X.Y.Z (commit by argocd-image-updater - every
#     FORWARD update is the Image Updater's; Jenkins writes the tags only for a
#     rollback, see jenkins-rollback.sh), the pipeline's own commit
#     (jenkins-gitops-galaxy) updated spec.info of app-dev
#   - app-dev is Synced/Healthy and runs X.Y.Z; the page through the Ingress shows it
#   - the Application resource itself shows the result (spec.info, set from Git)
#
# Takes about 5-8 minutes for the dev part (pod start, tests, two Kaniko builds,
# Trivy, the Image Updater's 30 s interval, rollout); since step 5e the same
# build then promotes the version to staging and prod (PROMOTE_TO_PROD defaults
# to true): about 9-12 minutes in all. The promotion itself is checked by
# jenkins-promote.sh. That is longer than the usual 60 s on purpose: it is a
# real build. The progress lines are printed as it runs.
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

BUILD_TIMEOUT=1200    # 20 min (incl. the promotion): the job's own timeout is 30 min
POLL_WAIT=100         # SCM polling runs once a minute

step "Starting point"
state="$(wait_synced_healthy app-dev)"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
before="$(dev_version)"
echo "app-dev runs     : $(deployed_versions)"
echo "Git (Gitea main) : $(git_image_versions)   ($IMAGES_FILE)"
echo "Page             : $(page_versions "$APP_URL")"
last="$(last_build_number)"
building="$(build_info "$last" 2>/dev/null | jq -r '.building' || echo false)"
verify "no pipeline is running now (last build #$last)" test "$building" != "true"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi

if [[ "${1:-}" == "--commit" ]]; then
  step "Code change on main: an empty commit, pushed to Gitea (polling starts the build)"
  # commit-tree: a new commit on top of Gitea's main with the same files.
  # The local branch, index and working tree are not touched.
  git fetch --quiet origin main
  commit="$(git commit-tree 'FETCH_HEAD^{tree}' -p FETCH_HEAD -m "demo: trigger the pipeline (empty commit from jenkins-run.sh)")"
  run git push --quiet origin "$commit:refs/heads/main"
  echo "pushed ${commit:0:7} by $(git log -1 --format='%an' "$commit") - waiting for the polling build"
  n="$(wait_build_for_commit "$last" "$commit" "$POLL_WAIT")" || { check 1 "a build for ${commit:0:7} started within $POLL_WAIT s"; finish; }
  check 0 "SCM polling started build #$n"
else
  step "Start the pipeline (Build with Parameters, DEMO_BROKEN=false)"
  n="$(trigger_build DEMO_BROKEN=false)"
  check 0 "build #$n started: $JENKINS_URL$JOB_PATH/$n/console"
fi

step "Pipeline progress (build #$n, max $((BUILD_TIMEOUT / 60)) min)"
result="$(follow_build "$n" "$BUILD_TIMEOUT")"
info="$(build_info "$n")"
version="$(jq -r '.displayName' <<<"$info" | awk '{print $2}')"
echo "Build $(jq -r '.displayName' <<<"$info"): $result - $(jq -r '.description // ""' <<<"$info")"
verify "build #$n result SUCCESS (got $result)" test "$result" = "SUCCESS"
is_semver "$version" || { check 1 "version from the build name ('$version')"; finish; }

step "Docker Hub: both images $version"
for c in "${IMAGES[@]}"; do
  env_version="$(crane config "$DOCKERHUB_REPO_PREFIX-$c:$version" 2>/dev/null | jq -r '.config.Env[]? | select(startswith("APP_VERSION="))' || true)"
  verify "$DOCKERHUB_REPO_PREFIX-$c:$version exists ($env_version)" test "$env_version" = "APP_VERSION=$version"
done

step "Git (Gitea main): who wrote what"
git fetch --quiet "$GIT_REPO_URL" main
run git --no-pager log -6 --format='%h  %<(22,trunc)%an  %s' FETCH_HEAD
verify "values-dev-images.yaml on main has $version for both images" \
  test "$(git_image_versions)" = "$version $version"
tag_author="$(git log -1 --format='%an' FETCH_HEAD -- "$IMAGES_FILE")"
verify "the tag commit (forward update) was made by the Image Updater (author '$tag_author')" \
  test "$tag_author" = "argocd-image-updater"
# Information, not a check: Publish creates both X.Y.Z tags about 1 s apart,
# so the Image Updater normally writes both in ONE commit. A run that falls
# exactly into that second writes them in two commits (harmless: the
# pipeline waits until Git has both).
tag_commit="$(git log -1 --format=%h FETCH_HEAD -- "$IMAGES_FILE")"
both="$(git show "$tag_commit" -- "$IMAGES_FILE" | grep -c "^+ *tag: \"$version\"" || true)"
publish_line="$(console "$n" | grep -o '>>> \[Publish\] both .*' | head -1 || true)"
echo "info: ${publish_line:->>> [Publish] (line not found)}"
if [[ "$both" == "2" ]]; then
  echo "info: the Image Updater wrote both tags in ONE commit ($tag_commit)"
else
  echo "info: the Image Updater wrote the tags in two commits (last: $tag_commit) - a run fell between the two tags"
fi
info_author="$(git log -1 --format='%an' FETCH_HEAD -- argocd/apps/app-dev.yaml)"
verify "spec.info of app-dev was committed by the pipeline (author '$info_author')" test "$info_author" = "jenkins-gitops-galaxy"

step "Cluster and page"
# Not a one-shot read: right after a rollout the HPA has no metrics for the
# new pods yet, and ArgoCD reports it Progressing for up to 2 min
# (docs/build-log.md, Group 4) - wait up to 60 s, like the start check.
state="$(wait_synced_healthy app-dev)"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
verify "app-dev runs $version (was $before): $(deployed_versions)" \
  test "$(deployed_versions)" = "backend=$version frontend=$version"
page="$(page_versions "$APP_URL")"
echo "$APP_URL -> $page"
verify "page shows Frontend $version and Backend $version" grep -q "Frontend $version.*Backend $version" <<<"$page"

step "The Application resource, updated by the pipeline through Git (spec.info)"
result_info="$(wait_pipeline_result "SUCCESS: $version live")"
run kubectl get application app-dev -n argocd -o jsonpath='{range .spec.info[*]}{.name}: {.value}{"\n"}{end}'
verify "spec.info 'Pipeline result' = 'SUCCESS: $version live' (got '$result_info')" test "$result_info" = "SUCCESS: $version live"

echo
echo "Note: Gitea main has new commits (Image Updater + pipeline) - run 'git pull' before your next commit."
finish
