#!/usr/bin/env bash
# image-updater-ignore.sh - review demo: MINOR and MAJOR versions are ignored
# (Git and the cluster stay unchanged).
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster, crane (scripts/install-tools.sh), read access to Gitea and Docker
# Hub push access (DOCKERHUB_* in security/secrets/secrets.env):
#   bash scripts/demo/image-updater-ignore.sh                 # next free minor + major
#   bash scripts/demo/image-updater-ignore.sh 1.3.0 4.0.0     # chosen minor + major
#
# Steps:
#   1. starting point: the Git commit, the version in Git, in the cluster and on the page
#   2. push a new MINOR (e.g. 1.1.0) and a new MAJOR (e.g. 2.0.0) version to
#      Docker Hub with crane (copies of the current images, APP_VERSION set)
#   3. wait until the Image Updater has finished a full check that started
#      AFTER the push (status.lastCheckedAt), and show its result line
#   4. prove nothing changed: same Git commit, same tags in Git, same images
#      in the cluster, same page
# Why they are ignored: the ImageUpdater constraint "~1.0" allows only 1.0.x.
# Minor/major versions may break compatibility, so a person must change the
# constraint on purpose.
# Takes about 30-50 s (the Image Updater checks every 30 s; that timer cannot
# be triggered from outside).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
need kubectl jq crane git curl
cd "$ROOT"

WAIT_CHECK=50      # max seconds for one full Image Updater check after the push
SETTLE=5           # a full check takes ~1-2 s; one that ENDS this late after the push began after it

step "Starting point"
state="$(kubectl get application app-dev -n argocd -o jsonpath='{.status.sync.status}/{.status.health.status}')"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
current="$(dev_version)"
major="${current%%.*}" minor_line="${current%.*}"
head_before="$(git_head)"
git_before="$(git_image_versions)"
deployed_before="$(deployed_versions)"
page_before="$(page_versions "$APP_URL")"
echo "Gitea main       : ${head_before:0:7}"
echo "Git tags         : $git_before   ($IMAGES_FILE)"
echo "app-dev runs     : $deployed_before"
echo "Page             : $page_before"
echo "Image Updater    : $(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.spec.applicationRefs[0].images[0].imageName}' | sed 's/.*:/constraint /') = $minor_line.x only"

step "Choose the versions"
minor="${1:-$(next_minor "$major")}"
major_v="${2:-$(next_major)}"
if ! is_semver "$minor" || ! is_semver "$major_v"; then echo "REFUSED: versions must be X.Y.Z"; exit 2; fi
if [[ "${minor%%.*}" != "$major" ]] || ! version_gt "${minor%.*}.0" "$minor_line.0"; then
  echo "REFUSED: $minor is not a MINOR update of $current (same major, higher minor)"; exit 2
fi
version_gt "${major_v%%.*}.0.0" "$major.0.0" || { echo "REFUSED: $major_v is not a MAJOR update of $current"; exit 2; }
used="$(used_versions)"
for v in "$minor" "$major_v"; do
  if grep -qx "$v" <<<"$used"; then echo "REFUSED: $v already exists on Docker Hub or is ignored - choose another"; exit 2; fi
done
echo "Minor version: $minor   Major version: $major_v"
if [[ -z "${1:-}" ]]; then
  echo "(The review text says 1.1.0 and 2.0.0. After the first run these exist, so the"
  echo " demo uses the next unused minor and major - the same test, repeatable.)"
fi

step "Push $minor and $major_v to Docker Hub (crane)"
registry_login
t_push="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
push_test_version "$minor" "$current"
push_test_version "$major_v" "$current"
tags="$(registry_versions | tr '\n' ' ')"
echo "Docker Hub tags now: $tags"
pushed() { grep -qw -- "$minor" <<<"$tags" && grep -qw -- "$major_v" <<<"$tags"; }
verify "$minor and $major_v are on Docker Hub (newer than $current)" pushed

step "Wait for a full Image Updater check after the push (max $WAIT_CHECK s)"
echo "NOTE: the Image Updater checks every 30 s; that timer cannot be triggered from outside."
after="$(date -u -d "$t_push + $SETTLE seconds" +%Y-%m-%dT%H:%M:%SZ)"
T0=$SECONDS checked=1
while (( SECONDS - T0 < WAIT_CHECK )); do
  if image_updater_checked_after "$after"; then checked=0; break; fi
  printf '  %2d s  last check: %s\n' $((SECONDS - T0)) \
    "$(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.status.lastCheckedAt}')"
  sleep 3
done
check "$checked" "Image Updater checked the registry after the push ($(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.status.lastCheckedAt}'))"
result="$(kubectl logs deployment/argocd-image-updater-controller -n "$IU_NS" --since-time="$t_push" 2>/dev/null \
          | grep 'Processing results' | tail -n 1 || true)"
echo "Image Updater result: ${result:-(no result line found)}"
# Both conditions together are the proof: the updater DID compare both images
# with Docker Hub (images_considered=2, so it saw $minor and $major_v) and
# still updated nothing. images_considered=0 would mean it skipped the images
# and proves nothing.
considered="$(grep -o 'images_considered=[0-9]*' <<<"$result" | cut -d= -f2)"
verify "it compared both images with Docker Hub (images_considered=${considered:-?}, expected 2)" \
  test "${considered:-0}" -eq 2
verify "it updated nothing (images_updated=0)" grep -q 'images_updated=0' <<<"$result"
sleep 3   # a write-back would be pushed right after the check; give it time to show up

step "Nothing changed"
head_after="$(git_head)"
git_after="$(git_image_versions)"
deployed_after="$(deployed_versions)"
page_after="$(page_versions "$APP_URL")"
echo "Gitea main   : ${head_before:0:7} -> ${head_after:0:7}"
echo "Git tags     : $git_before -> $git_after"
echo "app-dev runs : $deployed_before -> $deployed_after"
echo "Page         : $page_before -> $page_after"
verify "Git repository unchanged (no new commit on main)" test "$head_after" = "$head_before"
verify "values-dev-images.yaml still has $current" test "$git_after" = "$current $current"
verify "cluster still runs $current" test "$deployed_after" = "backend=$current frontend=$current"
verify "page still shows $current" grep -q "Frontend $current.*Backend $current" <<<"$page_after"

finish
