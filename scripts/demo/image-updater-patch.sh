#!/usr/bin/env bash
# image-updater-patch.sh - review demo: a new PATCH image is picked up automatically
# (Image Updater Git write-back -> ArgoCD sync -> new version live).
#
# Runs on the WSL laptop, in this repository, with kubectl connected to the
# cluster, crane (scripts/install-tools.sh), read access to Gitea and Docker
# Hub push access (DOCKERHUB_* in security/secrets/secrets.env):
#   bash scripts/demo/image-updater-patch.sh            # next free patch, e.g. 1.0.6
#   bash scripts/demo/image-updater-patch.sh 1.0.9      # a chosen patch version
#
# Steps:
#   1. starting point: the version app-dev runs, in Git and on the page
#   2. push the new version to Docker Hub with crane: a copy of the current
#      images with APP_VERSION=<new> (no Docker, no rebuild; the page of the
#      new image really shows <new>)
#   3. wait for the Image Updater's Git commit to values-dev-images.yaml
#   4. ArgoCD syncs that commit (a refresh is requested so it does not wait
#      for its 30 s poll), the pods roll to <new>
#   5. the page through the Ingress shows <new>
# The script itself never changes Git: the commit comes from the Image Updater.
#
# Takes about 45-75 s - longer than the usual 60 s on purpose: the Image
# Updater checks Docker Hub every 30 s, and that timer cannot be started from
# outside (a Docker Hub webhook cannot reach this home network).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
need kubectl jq crane git curl
cd "$ROOT"

WAIT_COMMIT=80      # max seconds for the Image Updater commit (interval 30 s + Git push)
WAIT_ROLLOUT=60     # max seconds for ArgoCD sync + rollout

step "Starting point"
state="$(kubectl get application app-dev -n argocd -o jsonpath='{.status.sync.status}/{.status.health.status}')"
verify "app-dev is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"
current="$(dev_version)"
constraint="$(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.spec.applicationRefs[0].images[0].imageName}')"
line="${constraint##*:~}"                                   # "~1.0" -> "1.0"
echo "app-dev runs     : $(deployed_versions)"
echo "Git (Gitea main) : $(git_image_versions)   ($IMAGES_FILE)"
echo "Page             : $(page_versions "$APP_URL")"
echo "Image Updater    : ${constraint#*:} = patch versions $line.x only"
head_before="$(git_head)"

step "Choose the new patch version"
if [[ -n "${1:-}" ]]; then
  new="$1"
  is_semver "$new" || { echo "REFUSED: '$new' is not a version X.Y.Z"; exit 2; }
  [[ "$new" == "$line".* ]] || { echo "REFUSED: $new is not a patch of $line.x - the Image Updater ignores it on purpose (see image-updater-ignore.sh)"; exit 2; }
  version_gt "$new" "$current" || { echo "REFUSED: $new is not higher than the version app-dev runs ($current) - it would be ignored, so it proves nothing"; exit 2; }
  if grep -qx "$new" <<<"$(used_versions)"; then
    echo "REFUSED: $new already exists on Docker Hub or is on the ignore list - choose an unused version"; exit 2
  fi
  echo "Using the given version $new."
else
  new="$(next_patch "$line")"
  echo "Using the next free patch version: $new"
  echo "Why not literally 1.0.1: app-dev already runs $current. Every pipeline run and"
  echo "demo creates a new patch, so 1.0.1 would be LOWER than the running version"
  echo "and correctly never deployed. The next free patch shows the same thing - a"
  echo "patch update is deployed automatically - and the demo can be repeated."
  echo "(Versions on the ignore list are skipped too.)"
fi

step "Push $new to Docker Hub (crane - copies the current images, sets APP_VERSION=$new)"
registry_login
push_test_version "$new" "$current"
for c in "${IMAGES[@]}"; do
  env_version="$(crane config "$DOCKERHUB_REPO_PREFIX-$c:$new" | jq -r '.config.Env[] | select(startswith("APP_VERSION="))')"
  verify "$DOCKERHUB_REPO_PREFIX-$c:$new is on Docker Hub ($env_version)" test "$env_version" = "APP_VERSION=$new"
done
T0=$SECONDS

step "Wait for the Image Updater's Git commit (max $WAIT_COMMIT s)"
echo "NOTE: the Image Updater checks Docker Hub every 30 s. That timer cannot be"
echo "      triggered from outside (a registry webhook cannot reach this home network),"
echo "      so this step alone can take up to ~35 s."
committed=1 head_now=""
for ((i = 0; i < WAIT_COMMIT; i += 3)); do
  head_now="$(git_head || true)"
  if [[ -n "$head_now" && "$head_now" != "$head_before" ]] && [[ "$(git_image_versions "$head_now")" == "$new $new" ]]; then
    committed=0
    break
  fi
  printf '  %2d s  main=%s  Image Updater last check: %s\n' $((SECONDS - T0)) "${head_now:0:7}" \
    "$(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.status.lastCheckedAt}')"
  sleep 3
done
check "$committed" "Git updated: values-dev-images.yaml on main has $new (after $((SECONDS - T0)) s)"
if [[ "$committed" -ne 0 ]]; then
  echo "Last Image Updater result (images_considered=0 = it found no matching image in app-dev):"
  kubectl logs deployment/argocd-image-updater-controller -n "$IU_NS" --since=2m 2>/dev/null \
    | grep 'Processing results' | tail -n 1 || true
fi
if [[ "$committed" -eq 0 ]]; then
  run git --no-pager log -1 --format='commit %h%nAuthor: %an <%ae>%nDate:   %ad%n%n    %B' "$head_now"
  run git --no-pager diff "$head_before" "$head_now" -- "$IMAGES_FILE"
  author="$(git log -1 --format='%an' "$head_now")"
  verify "the commit was made by the Image Updater (author '$author')" test "$author" = "argocd-image-updater"
  echo "ImageUpdater status.recentUpdates:"
  kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o json \
    | jq -r '.status.recentUpdates[]? | "  \(.alias): \(.image) -> \(.newVersion)"'
fi

step "ArgoCD syncs the commit, pods roll to $new (max $WAIT_ROLLOUT s)"
# Ask ArgoCD to read Git now instead of at its next 30 s poll.
run kubectl annotate application app-dev -n argocd argocd.argoproj.io/refresh=normal --overwrite
T1=$SECONDS rolled=1
while (( SECONDS - T1 < WAIT_ROLLOUT )); do
  app="$(kubectl get application app-dev -n argocd -o jsonpath='{.status.sync.revision} {.status.sync.status}/{.status.health.status}')"
  versions="$(deployed_versions)"
  printf '  %2d s  app-dev %s %s  |  %s\n' $((SECONDS - T1)) "${app:0:7}" "${app#* }" "$versions"
  if [[ "$app" == "$head_now Synced/Healthy" && "$versions" == "backend=$new frontend=$new" ]]; then
    rolled=0
    break
  fi
  sleep 3
done
check "$rolled" "ArgoCD synced commit ${head_now:0:7}: app-dev Synced/Healthy on $new"
run kubectl get pods -n "$APP_NS" -l app.kubernetes.io/name=gitops-galaxy \
  -o custom-columns='POD:.metadata.name,IMAGE:.spec.containers[0].image,READY:.status.containerStatuses[0].ready'

step "What users get (page through the Ingress)"
page="$(page_versions "$APP_URL")"
echo "$APP_URL -> $page"
verify "page shows Frontend $new and Backend $new" grep -q "Frontend $new.*Backend $new" <<<"$page"

echo
echo "Note: Gitea main now has the Image Updater's commit - run 'git pull' before your next commit."
finish
