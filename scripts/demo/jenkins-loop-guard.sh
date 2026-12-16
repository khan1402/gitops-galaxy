#!/usr/bin/env bash
# jenkins-loop-guard.sh - review demo: bot commits and [skip ci] commits do not start a build.
#
# Runs on the WSL laptop, in this repository, with push access to Gitea
# (remote "origin") and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-loop-guard.sh --push
# !! Pushes four EMPTY commits to main on Gitea (no file changes). Without
# --push it only explains what it would do.
#
# Why a loop guard: the pipeline's result is a Git commit (the Image Updater's
# tag commit, the pipeline's own spec.info/ignoreTags commit). Jenkins polls
# main, so without a guard each of those commits would start the next build.
#
# The four commits:
#   A  author "argocd-image-updater" (a bot name), no [skip ci]      -> bot rule
#   B  author "jenkins-gitops-galaxy" (the pipeline's name; its e-mail part
#      "jenkins" differs from the name - the loop guard must use the name)
#                                                                    -> bot rule
#   C  your own name, a title LONGER than 72 characters with "[skip ci]" at
#      the end (Jenkins' change log cuts titles at 72 characters - the loop
#      guard must read the full message)                             -> [skip ci] rule
#   D  your own name, "[skip ci]" only in the message BODY            -> [skip ci] rule
# Jenkins polls Gitea once a minute, starts ONE build for all four, and the
# loop guard (first stage, on the controller - no build pod) ends it as
# NOT_BUILT with the reason. Checks: the build is NOT_BUILT, the log shows
# all four verdicts, no build pod stage ran, Git and app-dev are unchanged.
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
TITLE_A="chore(demo): loop guard - bot author argocd-image-updater"
TITLE_B="ci(demo): loop guard - bot author jenkins-gitops-galaxy"
TITLE_C="demo: loop guard - a long commit title that Jenkins' change log cuts at seventy-two characters [skip ci]"
TITLE_D="demo: loop guard - skip marker only in the message body"

if [[ "${1:-}" != "--push" ]]; then
  echo "This demo pushes four EMPTY commits to main on Gitea (no file changes):"
  echo "  A: author argocd-image-updater   '$TITLE_A'"
  echo "  B: author jenkins-gitops-galaxy  '$TITLE_B'"
  echo "  C: $(git config user.name)  '$TITLE_C' (${#TITLE_C} characters)"
  echo "  D: $(git config user.name)  '$TITLE_D' + body with [skip ci]"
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

step "Push four empty commits to main (2 bot commits, 2 [skip ci] commits)"
# commit-tree: new commits on top of Gitea's main with the same files. The
# local branch, index and working tree are not touched.
git fetch --quiet origin main
# as_bot <name> <email> <command...>: run git with that author AND committer
# (the change log uses the committer's name).
as_bot() {
  GIT_AUTHOR_NAME="$1" GIT_AUTHOR_EMAIL="$2" GIT_COMMITTER_NAME="$1" GIT_COMMITTER_EMAIL="$2" "${@:3}"
}
a="$(as_bot argocd-image-updater argocd-image-updater@gitops-galaxy.local \
     git commit-tree 'FETCH_HEAD^{tree}' -p FETCH_HEAD -m "$TITLE_A")"
b="$(as_bot jenkins-gitops-galaxy jenkins@gitops-galaxy.local \
     git commit-tree 'FETCH_HEAD^{tree}' -p "$a" -m "$TITLE_B")"
c="$(git commit-tree 'FETCH_HEAD^{tree}' -p "$b" -m "$TITLE_C")"
d="$(git commit-tree 'FETCH_HEAD^{tree}' -p "$c" -m "$TITLE_D" \
     -m "The title has no marker. This body line has it: [skip ci]")"
run git push --quiet origin "$d:refs/heads/main"
run git --no-pager log -4 --format='%h  %<(22,trunc)%an  %s' "$d"
echo "title of ${c:0:7}: ${#TITLE_C} characters (Jenkins' change log title is cut at 72)"
T0=$SECONDS

step "Wait for Jenkins' poll (once a minute, max $POLL_WAIT s)"
n="$(wait_build_for_commit "$last" "$d" "$POLL_WAIT")" || { check 1 "a polling build for ${d:0:7} appeared within $POLL_WAIT s"; finish; }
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
verify "A ${a:0:7}: bot author argocd-image-updater" grep -q "${a:0:7}  argocd-image-updater: .*bot author - no build" <<<"$log"
verify "B ${b:0:7}: bot author jenkins-gitops-galaxy (by name, not e-mail)" \
  grep -q "${b:0:7}  jenkins-gitops-galaxy: .*bot author - no build" <<<"$log"
verify "C ${c:0:7}: [skip ci] at the end of a ${#TITLE_C}-character title" \
  grep -qF "${c:0:7}  $(git log -1 --format=%cn "$c"): $TITLE_C  -> [skip ci] in the title - no build" <<<"$log"
verify "D ${d:0:7}: [skip ci] only in the message body" grep -q "${d:0:7}  .*\[skip ci\] in the message body - no build" <<<"$log"
verify "no build pod stage ran (no 'Prepare' in the log)" bash -c '! grep -q ">>> \[Prepare\]" <<<"$1"' _ "$log"

step "Nothing else happened"
sleep 3
verify "no build after #$n was started" test "$(last_build_number)" = "$n"
verify "app-dev still runs the same versions ($versions)" test "$(deployed_versions)" = "$versions"

echo
echo "Note: Gitea main has four new commits - run 'git pull' before your next commit."
finish
