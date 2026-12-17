#!/usr/bin/env bash
# image-updater-status.sh - review demo: the ArgoCD Image Updater is installed and working.
#
# Runs on the WSL laptop (kubectl connected to the cluster), read-only:
#   bash scripts/demo/image-updater-status.sh
#
# Shows and checks:
#   - the Image Updater pod is running and ready (deployed by the ArgoCD
#     Application "image-updater", which is Synced/Healthy)
#   - its configuration is applied: check interval, Git commit author, the
#     ImageUpdater object for app-dev (semver ~1.0, Git write-back target)
#   - its logs show active image checks (one cycle every ~30 s)
#   - the status of the ImageUpdater object: last check, images managed
#   - the ignore list (versions rolled back by the pipeline)
# Finishes in a few seconds (up to ~1.5 min right after the pod was created).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=image-lib.sh
. "$(dirname "$0")/image-lib.sh"
need kubectl jq

DEPLOY=argocd-image-updater-controller
CM=argocd-image-updater-config

step "Pod and ArgoCD Application"
run kubectl get deployment,pods -n "$IU_NS" -l app.kubernetes.io/name=argocd-image-updater
# Right after a deploy the pod may still be starting: wait up to 60 s.
verify "Image Updater Deployment is Available (waited up to 60 s)" \
  kubectl wait deployment "$DEPLOY" -n "$IU_NS" --for=condition=Available --timeout=60s
image="$(kubectl get deployment "$DEPLOY" -n "$IU_NS" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
echo "Image: $image"
state="$(wait_synced_healthy image-updater)"
verify "ArgoCD Application image-updater is Synced/Healthy ($state)" test "$state" = "Synced/Healthy"

step "Configuration (ConfigMap $CM)"
cfg="$(kubectl get configmap "$CM" -n "$IU_NS" -o json 2>/dev/null || echo '{}')"
jq -r '(.data // {}) | to_entries[] | select(.key | test("^(interval|git\\.user|git\\.email|log\\.level)$")) | "  \(.key): \(.value)"' <<<"$cfg"
interval="$(jq -r '.data.interval // ""' <<<"$cfg")"
verify "check interval is 30s ('$interval')" test "$interval" = "30s"

step "ImageUpdater object for app-dev (what is updated, and how)"
iu="$(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o json 2>/dev/null || echo '{}')"
jq -r '"  write-back : \(.spec.writeBackConfig.method)",
       "  target     : \(.spec.writeBackConfig.gitConfig.writeBackTarget) (branch \(.spec.writeBackConfig.gitConfig.branch))",
       (.spec.applicationRefs[]? | "  application: \(.namePattern)  strategy: \(.commonUpdateSettings.updateStrategy)",
         (.images[]? | "  image      : \(.imageName)  -> \(.manifestTargets.helm.tag)"))' <<<"$iu"
method="$(jq -r '.spec.writeBackConfig.method' <<<"$iu")"
verify "write-back method is Git ($method)" grep -q '^git' <<<"$method"
constraints="$(jq -r '[.spec.applicationRefs[0]?.images[]?.imageName | sub(".*:"; "")] | unique | join(",")' <<<"$iu")"
verify "semver constraint is ~1.0 = patch updates only ('$constraints')" test "$constraints" = "~1.0"
run kubectl get imageupdater "$IU_NAME" -n "$IU_NS"
matched="$(jq -r '.status.applicationsMatched // 0' <<<"$iu")"
managed="$(jq -r '.status.imagesManaged // 0' <<<"$iu")"
matches_app_dev() { [[ "$matched" == 1 && "$managed" == 2 ]]; }
verify "it matched the Application app-dev ($matched) and manages both images ($managed)" matches_app_dev

step "Logs: active image checks (last 2 minutes)"
# A freshly started pod needs up to one interval (30 s) for its first check.
T0=$SECONDS
while :; do
  logs="$(kubectl logs deployment/"$DEPLOY" -n "$IU_NS" --since=2m 2>/dev/null || true)"
  grep -q 'Processing results' <<<"$logs" && break
  (( SECONDS - T0 >= ${DEMO_SYNC_WAIT:-45} )) && break   # DEMO_SYNC_WAIT: validate.sh offline test only
  echo "  waiting for the first check cycle ... $((SECONDS - T0)) s"
  sleep 5
done
grep -E 'Starting image update cycle|Processing results' <<<"$logs" | tail -n 6 || true
cycles="$(grep -c 'Processing results' <<<"$logs" || true)"
verify "Image Updater finished $cycles check cycle(s) in the last 2 min (one every 30 s)" test "$cycles" -ge 1
# "images_considered" counts the images it really compared with Docker Hub.
# 0 means it found no matching image running in app-dev and skipped both -
# then it can never update anything, even though the log looks busy.
last_result="$(grep 'Processing results' <<<"$logs" | tail -n 1 || true)"
considered="$(grep -o 'images_considered=[0-9]*' <<<"$last_result" | cut -d= -f2)" || considered=""
verify "the last check considered both images (images_considered=${considered:-?}, expected 2)" \
  test "${considered:-0}" -eq 2
last="$(jq -r '.status.lastCheckedAt // "never"' <<<"$iu")"
echo "status.lastCheckedAt: $last   (now: $(date -u +%Y-%m-%dT%H:%M:%SZ))"

step "Versions"
echo "app-dev runs     : $(deployed_versions)"
echo "Git (Gitea main) : $(git_image_versions 2>/dev/null || echo 'unknown - git fetch failed')   ($IMAGES_FILE)"
echo "Ignored versions (rolled back by the pipeline, never deployed again):"
ignored="$(ignored_versions 2>/dev/null)" || ignored=""
if [[ -n "$ignored" ]]; then
  while IFS= read -r tag; do echo "  $tag"; done <<<"$ignored"
else
  echo "  (none)"
fi

finish
