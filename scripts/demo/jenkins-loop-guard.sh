#!/usr/bin/env bash
# jenkins-loop-guard.sh - review demo: bot commits and [skip ci] commits do not start a build.
#
# Runs on the WSL laptop, in this repository, with push access to Gitea
# (remote "origin") and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-loop-guard.sh --push
# !! Pushes two EMPTY commits to main on Gitea (no file changes). Without
# --push it only explains what it would do.
#
# Why a loop guard: the pipeline's result is a Git commit (the Image Updater's
# tag commit, the pipeline's own spec.info/ignoreTags commit). Jenkins polls
# main, so without a guard each of those commits would start the next build.
#
# The two commits:
#   A  author "argocd-image-updater" (a bot name), no [skip ci]   -> bot rule
#   B  your own name, title with "[skip ci]"                       -> [skip ci] rule
# Jenkins polls Gitea once a minute, starts ONE build for both, and the
# loop guard (first stage, on the controller - no build pod) ends it as
# NOT_BUILT with the reason. Checks: the build is NOT_BUILT, the log shows
# both verdicts, no build pod stage ran, Git and app-dev are unchanged.
#
# Takes about 40-90 s: most of it is the wait for Jenkins' once-a-minute poll
# (a webhook from Gitea cannot reach this home network).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
# shellcheck source=jenkins-lib.sh
. "$(dirname "$0")/jenkins-lib.sh"
need kubectl jq git curl
cd "$ROOT"

POLL_WAIT=100

if [[ "${1:-}" != "--push" ]]; then
  echo "This demo pushes two EMPTY commits to main on Gitea (no file changes):"
  echo "  A: author argocd-image-updater   'chore(demo): loop guard - bot author'"
  echo "  B: $(git config user.name)       'demo: loop guard - [skip ci] in the title [skip ci]'"
  echo "Run it with:  bash scripts/demo/jenkins-loop-guard.sh --push"
  exit 2
fi
jenkins_login

step "Starting point"
last="$(last_build_number)"
building="$(build_info "$last" 2>/dev/null | jq -r '.building' || echo false)"
verify "no pipeline is running now (last build #$last)" test "$building" != "true"
versions="$(deployed_versions)"
echo "app-dev runs: $versions"
if [[ "$DEMO_FAILED" -ne 0 ]]; then finish; fi

step "Push two empty commits to main (a bot commit and a [skip ci] commit)"
# commit-tree: new commits on top of Gitea's main with the same files. The
# local branch, index and working tree are not touched.
git fetch --quiet origin main
a="$(GIT_AUTHOR_NAME=argocd-image-updater GIT_AUTHOR_EMAIL=argocd-image-updater@gitops-galaxy.local \
     GIT_COMMITTER_NAME=argocd-image-updater GIT_COMMITTER_EMAIL=argocd-image-updater@gitops-galaxy.local \
     git commit-tree 'FETCH_HEAD^{tree}' -p FETCH_HEAD -m "chore(demo): loop guard - bot author")"
b="$(git commit-tree 'FETCH_HEAD^{tree}' -p "$a" -m "demo: loop guard - [skip ci] in the title [skip ci]")"
run git push --quiet origin "$b:refs/heads/main"
run git --no-pager log -2 --format='%h  %<(22,trunc)%an  %s' "$b"
T0=$SECONDS

step "Wait for Jenkins' poll (once a minute, max $POLL_WAIT s)"
n="$(wait_build_for_commit "$last" "$b" "$POLL_WAIT")" || { check 1 "a polling build for ${b:0:7} appeared within $POLL_WAIT s"; finish; }
check 0 "SCM polling started build #$n after $((SECONDS - T0)) s"
for _ in $(seq 1 30); do
  [[ "$(build_info "$n" | jq -r .building)" == "false" ]] && break
  sleep 2
done

step "Build #$n: what the loop guard decided"
info="$(build_info "$n")"
log="$(console "$n" | sed 's/\x1b\[[0-9;]*m//g' || true)"     # without colour codes
grep -E 'Loop guard|      [0-9a-f]{7}  ' <<<"$log" | sed -E 's/^.*(>>> )/  \1/; s/^.*(      [0-9a-f]{7}  )/  \1/' || true
result="$(jq -r .result <<<"$info")"
echo "Result: $result - $(jq -r '.description // ""' <<<"$info")"
verify "build #$n ended NOT_BUILT (got $result)" test "$result" = "NOT_BUILT"
verify "commit ${a:0:7} was recognised as a bot commit" grep -q "${a:0:7}  argocd-image-updater.*bot author - no build" <<<"$log"
verify "commit ${b:0:7} was recognised by [skip ci]" grep -q "${b:0:7}  .*\[skip ci\] - no build" <<<"$log"
verify "no build pod stage ran (no 'Prepare' in the log)" bash -c '! grep -q ">>> \[Prepare\]" <<<"$1"' _ "$log"

step "Nothing else happened"
sleep 3
verify "no build after #$n was started" test "$(last_build_number)" = "$n"
verify "app-dev still runs the same versions ($versions)" test "$(deployed_versions)" = "$versions"

echo
echo "Note: Gitea main has two new commits - run 'git pull' before your next commit."
finish
