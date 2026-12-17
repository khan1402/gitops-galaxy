#!/usr/bin/env bash
# jenkins-promote.sh - review demo: promotion dev -> staging -> prod by the Jenkins pipeline.
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-promote.sh                    full build: new version X.Y.Z on dev,
#                                                           then staging, then prod
#   bash scripts/demo/jenkins-promote.sh --no-prod          the same with PROMOTE_TO_PROD=false:
#                                                           stops after staging, prod is not touched
#   bash scripts/demo/jenkins-promote.sh --version X.Y.Z    PROMOTE_VERSION: no build, promote the
#                                                           version app-dev runs now
#   (--version and --no-prod can be combined)
#
# Shows the three environments BEFORE and AFTER (Git tags, live pods, the page
# through each Ingress, spec.info of app-dev/app-staging/app-prod) and checks:
#   - build result SUCCESS
#   - staging (and prod, unless --no-prod) run the version in Git, pods and page
#   - with --no-prod: prod has exactly what it had before
#   - spec.info "Pipeline result" of each promoted Application = "SUCCESS: ... live on <env>"
#   - the promotion commits on main: author jenkins-gitops-galaxy, "[skip ci]" in the title
#   - the loop guard: no build starts because of those commits (waits 70 s for SCM polling)
#
# How long it takes (honest numbers - real builds, not a 60 s demo):
#   full build      about 9-12 min (the dev part as in jenkins-run.sh: 5-8 min,
#                   then about 1.5-2 min per environment) + 70 s loop-guard wait
#   --version       about 3-5 min (pod start, 2 promotions) + 70 s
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
GUARD_WAIT=70         # SCM polling runs once a minute

version_arg="" to_prod=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) version_arg="${2:-}"; shift 2 ;;
    --no-prod) to_prod=false; shift ;;
    *) echo "usage: $0 [--version X.Y.Z] [--no-prod]"; exit 2 ;;
  esac
done

step "Starting point: the three environments"
for e in dev staging prod; do
  state="$(wait_synced_healthy "app-$e")"
  verify "app-$e is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
done
show_environments
staging_before="$(git_env_versions staging || true)"
prod_before="$(git_env_versions prod || true)"
prod_result_before="$(app_info prod "Pipeline result")"
if [[ -n "$version_arg" ]]; then
  verify "PROMOTE_VERSION $version_arg = the version app-dev runs ($(env_versions dev))" \
    test "$(env_versions dev)" = "backend=$version_arg frontend=$version_arg"
fi
last="$(last_build_number)"
building="$(build_info "$last" 2>/dev/null | jq -r '.building' || echo false)"
verify "no pipeline is running now (last build #$last)" test "$building" != "true"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi

step "Start the pipeline (PROMOTE_TO_PROD=$to_prod${version_arg:+, PROMOTE_VERSION=$version_arg})"
n="$(trigger_build DEMO_BROKEN=false DEMO_FAIL_STAGING=false PROMOTE_TO_PROD="$to_prod" PROMOTE_VERSION="$version_arg")"
check 0 "build #$n started: $JENKINS_URL$JOB_PATH/$n/console"

step "Pipeline progress (build #$n, max $((BUILD_TIMEOUT / 60)) min)"
result="$(follow_build "$n" "$BUILD_TIMEOUT")"
info="$(build_info "$n")"
version="$(jq -r '.displayName' <<<"$info" | awk '{print $2}')"
echo "Build $(jq -r '.displayName' <<<"$info"): $result - $(jq -r '.description // ""' <<<"$info")"
verify "build #$n result SUCCESS (got $result)" test "$result" = "SUCCESS"
is_semver "$version" || { check 1 "version from the build name ('$version')"; finish; }

step "After: the three environments"
# 150 s, not 60: right after a rollout the frontend HPA has no metrics yet and
# ArgoCD shows the app Progressing for up to ~2 min (Group 4; build #38).
for e in dev staging prod; do
  state="$(wait_synced_healthy "app-$e" 150)"
  verify "app-$e is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
done
show_environments
promoted=(staging)
[[ "$to_prod" == true ]] && promoted+=(prod)
for e in dev "${promoted[@]}"; do
  verify "$e: Git values-$e-images.yaml = $version for both images" test "$(git_env_versions "$e")" = "$version $version"
  verify "$e: pods run $version ($(env_versions "$e"))" test "$(env_versions "$e")" = "backend=$version frontend=$version"
  page="$(page_versions "http://app-$e.$APP_DOMAIN/")"
  verify "$e: page shows Frontend $version and Backend $version ($page)" grep -q "Frontend $version.*Backend $version" <<<"$page"
done
want="SUCCESS: $version live on staging (promoted from dev)"
got="$(wait_env_result staging "$want")"
verify "app-staging spec.info 'Pipeline result' = '$want' (got '$got')" test "$got" = "$want"
if [[ "$to_prod" == true ]]; then
  want="SUCCESS: $version live on prod (promoted from staging)"
  got="$(wait_env_result prod "$want")"
  verify "app-prod spec.info 'Pipeline result' = '$want' (got '$got')" test "$got" = "$want"
  echo "(staging before: $staging_before, prod before: $prod_before)"
else
  verify "PROMOTE_TO_PROD=false: prod Git still $prod_before" test "$(git_env_versions prod)" = "$prod_before"
  verify "PROMOTE_TO_PROD=false: prod spec.info unchanged ('$prod_result_before')" \
    test "$(app_info prod "Pipeline result")" = "$prod_result_before"
  log="$(console "$n" | sed 's/\x1b\[[0-9;]*m//g')"
  verify "the log says: [Promote to prod] skipped: PROMOTE_TO_PROD=false" \
    grep -q "Promote to prod\] skipped: PROMOTE_TO_PROD=false" <<<"$log"
fi

step "Git (Gitea main): the promotion commits"
git fetch --quiet "$GIT_REPO_URL" main
run git --no-pager log -8 --format='%h  %<(22,trunc)%an  %s' FETCH_HEAD
for e in "${promoted[@]}"; do
  line="$(git log -1 --format='%an|%s' FETCH_HEAD -- "charts/gitops-galaxy/values-$e-images.yaml")"
  verify "values-$e-images.yaml last changed by jenkins-gitops-galaxy with [skip ci] ($line)" \
    grep -Eq '^jenkins-gitops-galaxy\|ci\(jenkins\): promote .*\[skip ci\]$' <<<"$line"
done

step "Loop guard: the promotion commits start no build (wait $GUARD_WAIT s for SCM polling)"
sleep "$GUARD_WAIT"
newest="$(last_build_number)"
if (( newest == n )); then
  check 0 "no build after #$n"
else
  r="$(build_info "$newest" | jq -r '.result')"
  verify "build #$newest (started by polling) was skipped by the loop guard (result $r)" test "$r" = "NOT_BUILT"
fi

echo
echo "Note: Gitea main has new commits (pipeline) - run 'git pull' before your next commit."
finish
