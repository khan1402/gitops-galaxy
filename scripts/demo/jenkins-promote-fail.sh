#!/usr/bin/env bash
# jenkins-promote-fail.sh - review demo: a failed promotion to staging is rolled back, prod is untouched.
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-promote-fail.sh                  full build with DEMO_FAIL_STAGING=true
#   bash scripts/demo/jenkins-promote-fail.sh --version X.Y.Z  no build: PROMOTE_VERSION=X.Y.Z with
#                                                              DEMO_FAIL_STAGING=true (X.Y.Z must be
#                                                              what app-dev runs and NOT what staging
#                                                              runs - otherwise there is nothing to
#                                                              roll back to; checked first)
#
# The failure is a DEMO, labelled as such in the Jenkins log and in Slack:
# DEMO_FAIL_STAGING=true makes ONLY the staging health check expect the page
# text "Frontend X.Y.Z-DEMO-WRONG". The new version really runs on staging;
# the real requests through the staging Ingress do not show that text, so the
# check fails. Everything after it is the real rollback path.
#
# Checks:
#   - build result FAILURE (no fake success); the log has the DEMO line, the
#     staging ROLLBACK SUCCEEDED line, and "Promote to prod" was skipped
#   - dev runs the new version (it passed dev; it is NOT added to the dev ignoreTags)
#   - staging runs its version from before again: Git, pods, page; spec.info
#     "FAILED: X.Y.Z on staging - rolled back to <before>"
#   - prod: Git, pods and spec.info exactly as before
#   - the rollback commit: author jenkins-gitops-galaxy, [skip ci]
# Not checked here (look at it): the Slack message in #deployments, titled
# "DEMO (DEMO_FAIL_STAGING) - :warning: Stage "Promote to staging" failed ...".
#
# How long it takes (real builds): full build about 9-12 min; --version about 3-5 min.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
# shellcheck source=jenkins-lib.sh
. "$(dirname "$0")/jenkins-lib.sh"
need kubectl jq git curl
cd "$ROOT"
jenkins_login

BUILD_TIMEOUT=1200    # 20 min: the job's own timeout is 30 min

version_arg=""
case "${1:-}" in
  --version) version_arg="${2:-}" ;;
  "") ;;
  *) echo "usage: $0 [--version X.Y.Z]"; exit 2 ;;
esac

step "Starting point: the three environments"
for e in dev staging prod; do
  state="$(wait_synced_healthy "app-$e")"
  verify "app-$e is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
done
show_environments
staging_before="$(git_env_versions staging || true)"
staging_before="${staging_before%% *}"
prod_before_git="$(git_env_versions prod || true)"
prod_before_pods="$(env_versions prod)"
prod_result_before="$(app_info prod "Pipeline result")"
if [[ -n "$version_arg" ]]; then
  verify "PROMOTE_VERSION $version_arg = the version app-dev runs ($(env_versions dev))" \
    test "$(env_versions dev)" = "backend=$version_arg frontend=$version_arg"
  verify "staging does not run $version_arg yet (it runs $staging_before) - so there is a version to roll back to" \
    test "$staging_before" != "$version_arg"
fi
last="$(last_build_number)"
building="$(build_info "$last" 2>/dev/null | jq -r '.building' || echo false)"
verify "no pipeline is running now (last build #$last)" test "$building" != "true"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi

step "Start the pipeline: DEMO_FAIL_STAGING=true${version_arg:+, PROMOTE_VERSION=$version_arg}"
n="$(trigger_build DEMO_BROKEN=false DEMO_FAIL_STAGING=true PROMOTE_TO_PROD=true PROMOTE_VERSION="$version_arg")"
check 0 "build #$n started: $JENKINS_URL$JOB_PATH/$n/console"

step "Pipeline progress (build #$n, max $((BUILD_TIMEOUT / 60)) min)"
result="$(follow_build "$n" "$BUILD_TIMEOUT")"
info="$(build_info "$n")"
version="$(jq -r '.displayName' <<<"$info" | awk '{print $2}')"
echo "Build $(jq -r '.displayName' <<<"$info"): $result - $(jq -r '.description // ""' <<<"$info")"
verify "build #$n result FAILURE - a failed promotion is not reported as success (got $result)" test "$result" = "FAILURE"
is_semver "$version" || { check 1 "version from the build name ('$version')"; finish; }
log="$(console "$n" | sed 's/\x1b\[[0-9;]*m//g')"
verify "the log labels the failure: 'DEMO (DEMO_FAIL_STAGING=true)'" grep -q "Promote to staging\] DEMO (DEMO_FAIL_STAGING=true)" <<<"$log"
verify "the log has '[Promote to staging] ROLLBACK 3/3 SUCCEEDED'" grep -q "Promote to staging\] ROLLBACK 3/3 SUCCEEDED" <<<"$log"
verify "stage 'Promote to prod' did not run (skipped)" grep -q 'Stage "Promote to prod" skipped' <<<"$log"

step "After: the three environments"
# 150 s, not 60: right after a rollout the frontend HPA has no metrics yet and
# ArgoCD shows the app Progressing for up to ~2 min (Group 4; build #38).
for e in dev staging prod; do
  state="$(wait_synced_healthy "app-$e" 150)"
  verify "app-$e is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
done
show_environments
verify "dev keeps $version (Git): it passed dev" test "$(git_env_versions dev)" = "$version $version"
verify "dev keeps $version (pods): $(env_versions dev)" test "$(env_versions dev)" = "backend=$version frontend=$version"
ignored="$(ignored_versions 2>/dev/null || true)"
verify "$version is NOT in the dev ignoreTags (a staging failure does not block dev)" \
  bash -c '! grep -qxF "$1" <<<"$2"' _ "$version" "$ignored"
verify "staging rolled back: Git values-staging-images.yaml = $staging_before again" \
  test "$(git_env_versions staging)" = "$staging_before $staging_before"
verify "staging rolled back: pods run $staging_before ($(env_versions staging))" \
  test "$(env_versions staging)" = "backend=$staging_before frontend=$staging_before"
page="$(page_versions "http://app-staging.$APP_DOMAIN/")"
verify "staging page shows Frontend $staging_before and Backend $staging_before ($page)" \
  grep -q "Frontend $staging_before.*Backend $staging_before" <<<"$page"
want="FAILED: $version on staging - rolled back to $staging_before"
got="$(wait_env_result staging "$want")"
verify "app-staging spec.info 'Pipeline result' = '$want' (got '$got')" test "$got" = "$want"
verify "prod untouched: Git still '$prod_before_git'" test "$(git_env_versions prod)" = "$prod_before_git"
verify "prod untouched: pods still $prod_before_pods" test "$(env_versions prod)" = "$prod_before_pods"
verify "prod untouched: spec.info still '$prod_result_before'" test "$(app_info prod "Pipeline result")" = "$prod_result_before"

step "Git (Gitea main): promotion and rollback of staging"
git fetch --quiet "$GIT_REPO_URL" main
run git --no-pager log -8 --format='%h  %<(22,trunc)%an  %s' FETCH_HEAD -- charts/gitops-galaxy/values-staging-images.yaml argocd/apps/app-staging.yaml
line="$(git log -1 --format='%an|%s' FETCH_HEAD -- charts/gitops-galaxy/values-staging-images.yaml)"
verify "last change of values-staging-images.yaml = the rollback commit by jenkins-gitops-galaxy with [skip ci] ($line)" \
  grep -Eq "^jenkins-gitops-galaxy\|ci\(jenkins\): roll back app-staging to $staging_before .*\[skip ci\]$" <<<"$line"

echo
echo "Look at Slack #deployments: 'DEMO (DEMO_FAIL_STAGING) - :warning: Stage \"Promote to staging\" failed - that environment rolled back'."
echo "Note: Gitea main has new commits (pipeline) - run 'git pull' before your next commit."
finish
