#!/usr/bin/env bash
# image-lib.sh - shared helpers for the image demos (Image Updater, pipeline).
#
# Not run directly: loaded after lib.sh by
#   scripts/demo/image-updater-*.sh, scripts/demo/jenkins-*.sh
# Runs on the WSL laptop, with kubectl connected to the cluster, crane
# (scripts/install-tools.sh) and push access to Docker Hub
# (DOCKERHUB_USERNAME / DOCKERHUB_TOKEN in security/secrets/secrets.env).
#
# Versions are strict X.Y.Z. Backend and frontend always share one version.
#
# Helpers:
#   dev_version              version app-dev runs now (live Deployments)
#   git_image_versions       the two tags in values-dev-images.yaml on Gitea (main)
#   registry_versions        all X.Y.Z tags of both images on Docker Hub
#   ignored_versions         the ImageUpdater ignore list (rolled-back versions)
#   next_patch / next_minor / next_major   next version that is not used yet
#   version_gt A B           true if A > B
#   registry_login           log crane in to Docker Hub (temporary config)
#   push_test_version NEW    copy the current dev images as NEW, with APP_VERSION=NEW
#   wait_pipeline_result WANT [SEC]  wait (default 60 s) until app-dev's spec.info
#                            "Pipeline result" is WANT; prints the value it ends with
# Promotion (step 5e) - <env> is dev, staging or prod:
#   env_versions ENV         "backend=<tag> frontend=<tag>" of app-<env> (live Deployments)
#   git_env_versions ENV     the two tags in values-<env>-images.yaml on main (fetched first)
#   app_info ENV NAME        one spec.info value of the Application app-<env>
#   wait_env_result ENV WANT [SEC]  like wait_pipeline_result, for app-<env>
#   show_environments        Git tags, live pods, page and spec.info of all three

# Shared settings, used by the scripts that load this file.
# shellcheck disable=SC2034
DOCKERHUB_REPO_PREFIX="zeek14/galaxy"
IMAGES=(backend frontend)
APP_NS=app-dev
IU_NS=argocd
IU_NAME=app-dev                                  # the ImageUpdater object
IMAGES_FILE=charts/gitops-galaxy/values-dev-images.yaml
GIT_REPO_URL="https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git"
APP_DOMAIN="192.168.0.122.nip.io"               # app-<env>.APP_DOMAIN = Ingress host of <env>
APP_URL="http://app-dev.$APP_DOMAIN/"

# wait_pipeline_result <want> [seconds]: the pipeline's last Git commit
# (spec.info) reaches the Application through the root app - usually within
# seconds, but a slow ArgoCD poll can add up to a minute.
wait_pipeline_result() {
  local want="$1" timeout="${2:-60}" start=$SECONDS now
  while true; do
    now="$(kubectl get application app-dev -n argocd -o jsonpath='{.spec.info[?(@.name=="Pipeline result")].value}' 2>/dev/null || true)"
    if [[ "$now" == "$want" ]] || (( SECONDS - start >= timeout )); then
      echo "$now"; return 0
    fi
    printf '  %2d s  spec.info "Pipeline result" is "%s" - waiting (max %d s)\n' "$((SECONDS - start))" "$now" "$timeout" >&2
    sleep 3
  done
}

is_semver() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# version_gt A B: true if A is a higher version than B (sort -V orders X.Y.Z correctly).
version_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; }

# dev_version: the tag app-dev runs now, read from the live backend Deployment.
dev_version() {
  local image
  image="$(kubectl get deployment gitops-galaxy-backend -n "$APP_NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "${image##*:}"
}

# deployed_versions: "backend=<tag> frontend=<tag>" from the live Deployments.
deployed_versions() {
  local c out=""
  for c in "${IMAGES[@]}"; do
    out+="$c=$(kubectl get deployment "gitops-galaxy-$c" -n "$APP_NS" -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://') "
  done
  echo "${out% }"
}

# git_head: newest commit of main on Gitea (without changing the local checkout).
git_head() { timeout 15 git ls-remote "$GIT_REPO_URL" refs/heads/main | cut -f1; }

# git_image_versions [commit]: the two tags in values-dev-images.yaml at that
# commit (default: main on Gitea, fetched first), e.g. "1.0.5 1.0.5".
git_image_versions() {
  git -C "$ROOT" fetch --quiet "$GIT_REPO_URL" main 2>/dev/null || return 1
  git -C "$ROOT" show "${1:-FETCH_HEAD}:$IMAGES_FILE" | grep -o 'tag: "[^"]*"' | cut -d'"' -f2 | xargs
}

# registry_versions: every X.Y.Z tag of either image on Docker Hub, sorted.
registry_versions() {
  local c
  for c in "${IMAGES[@]}"; do crane ls "$DOCKERHUB_REPO_PREFIX-$c"; done \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -uV
}

# ignored_versions: the ignore list of the ImageUpdater (live object), one per line.
ignored_versions() {
  kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o json \
    | jq -r '.spec.applicationRefs[0].commonUpdateSettings.ignoreTags // [] | .[]'
}

# used_versions: registry tags + ignored versions. A version in either list
# is never reused (an ignored version may even be missing from the registry).
used_versions() { { registry_versions; ignored_versions | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true; } | sort -uV; }

# next_patch <X.Y>: X.Y.(highest used patch + 1)
next_patch() {
  local line="$1" last
  last="$(used_versions | grep -E "^${line//./\\.}\.[0-9]+$" | tail -n 1)"
  [[ -z "$last" ]] && { echo "$line.0"; return; }
  echo "$line.$(( ${last##*.} + 1 ))"
}
# next_minor <X>: X.(highest used minor + 1).0
next_minor() {
  local major="$1" last
  last="$(used_versions | grep -E "^$major\.[0-9]+\.[0-9]+$" | cut -d. -f2 | sort -n | tail -n 1)"
  echo "$major.$(( ${last:-0} + 1 )).0"
}
# next_major: (highest used major + 1).0.0
next_major() {
  local last
  last="$(used_versions | cut -d. -f1 | sort -n | tail -n 1)"
  echo "$(( ${last:-0} + 1 )).0.0"
}

# registry_login: crane logs in to Docker Hub with the values from secrets.env.
# The login is kept in a TEMPORARY Docker config (DOCKER_CONFIG), deleted when
# the script ends - the token is never written to ~/.docker.
registry_login() {
  local env_file="$ROOT/security/secrets/secrets.env" user
  [[ -f "$env_file" ]] || { echo "ERROR: $env_file not found"; return 1; }
  DOCKER_CONFIG="$(mktemp -d)"
  export DOCKER_CONFIG
  # shellcheck disable=SC2064   # expand now: delete exactly this directory later
  trap "rm -rf '$DOCKER_CONFIG'" EXIT
  # Read the two values in a subshell: nothing else from secrets.env is loaded here.
  user="$(bash -c 'set -a; . "$1"; printf %s "$DOCKERHUB_USERNAME"' _ "$env_file")"
  bash -c 'set -a; . "$1"; printf %s "$DOCKERHUB_TOKEN"' _ "$env_file" \
    | crane auth login index.docker.io --username "$user" --password-stdin >/dev/null
}

# push_test_version <new> [base]: make the images <new> from the images <base>
# (default: what app-dev runs now) WITHOUT Docker and without a rebuild:
# crane copies the image in the registry and changes only its configuration -
# APP_VERSION=<new> (the version the page shows) and the OCI version label.
# The page of the new image therefore really shows <new>.
push_test_version() {
  local new="$1" base="${2:-$(dev_version)}" c
  for c in "${IMAGES[@]}"; do
    run crane mutate "$DOCKERHUB_REPO_PREFIX-$c:$base" \
      --env "APP_VERSION=$new" \
      --label "org.opencontainers.image.version=$new" \
      --tag "$DOCKERHUB_REPO_PREFIX-$c:$new"
  done
}

# image_updater_checked_after <RFC3339 time>: true when the Image Updater
# finished a check of app-dev after that time (status.lastCheckedAt).
image_updater_checked_after() {
  local last
  last="$(kubectl get imageupdater "$IU_NAME" -n "$IU_NS" -o jsonpath='{.status.lastCheckedAt}')"
  [[ -n "$last" && "$last" > "$1" ]]
}

# --- Promotion (step 5e) ------------------------------------------------------

env_versions() {
  local c out=""
  for c in "${IMAGES[@]}"; do
    out+="$c=$(kubectl get deployment "gitops-galaxy-$c" -n "app-$1" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed 's/.*://') "
  done
  echo "${out% }"
}

git_env_versions() {
  git -C "$ROOT" fetch --quiet "$GIT_REPO_URL" main 2>/dev/null || return 1
  git -C "$ROOT" show "FETCH_HEAD:charts/gitops-galaxy/values-$1-images.yaml" | grep -o 'tag: "[^"]*"' | cut -d'"' -f2 | xargs
}

app_info() {
  kubectl get application "app-$1" -n argocd -o jsonpath="{.spec.info[?(@.name==\"$2\")].value}" 2>/dev/null || true
}

wait_env_result() {
  local env="$1" want="$2" timeout="${3:-60}" start=$SECONDS now
  while true; do
    now="$(app_info "$env" "Pipeline result")"
    if [[ "$now" == "$want" ]] || (( SECONDS - start >= timeout )); then
      echo "$now"; return 0
    fi
    printf '  %2d s  app-%s "Pipeline result" is "%s" - waiting (max %d s)\n' "$((SECONDS - start))" "$env" "$now" "$timeout" >&2
    sleep 3
  done
}

show_environments() {
  local e
  for e in dev staging prod; do
    printf '  %-8s Git %-15s pods %-36s page %s\n' "$e" "$(git_env_versions "$e" || echo '?')" \
      "$(env_versions "$e")" "$(page_versions "http://app-$e.$APP_DOMAIN/")"
    printf '  %-8s spec.info: build "%s", result "%s"\n' "" "$(app_info "$e" "Pipeline build")" "$(app_info "$e" "Pipeline result")"
  done
}
