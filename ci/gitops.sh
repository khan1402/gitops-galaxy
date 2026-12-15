#!/usr/bin/env bash
# gitops.sh - everything the pipeline reads from or writes to Git (main on Gitea).
#
# Runs in the build pod's "tools" container (Jenkinsfile), in the workspace.
# Needs: git, python3 with PyYAML, and these environment variables:
#   REPO_URL                 the Gitea repository (https)
#   GIT_USERNAME/GIT_PASSWORD Gitea login, given by Jenkins (withCredentials):
#                            the read-only token for reads, JENKINS_GIT_WRITE_TOKEN
#                            for "record"
#   BOT_NAME / BOT_EMAIL     author of the pipeline's commits (record only)
#
#   bash ci/gitops.sh line                      "1.0" - the version line the Image Updater follows
#   bash ci/gitops.sh ignored                   ignored versions (ignoreTags), one per line
#   bash ci/gitops.sh images                    "<backend tag> <frontend tag>" on main
#   bash ci/gitops.sh wait-images <want> <sec>  wait until both tags on main are <want>
#   bash ci/gitops.sh wait-images '!<v>' <sec>  wait until both tags are the same and NOT <v>
#   bash ci/gitops.sh record --build <text> --result <text> --message <title> [--ignore <version>]
#
# Who writes what (one writer per file, see argocd/image-updater/app-dev.yaml):
#   the Image Updater writes the image tags (values-dev-images.yaml) - never this script
#   this script writes ONLY: ignoreTags in argocd/image-updater/app-dev.yaml and
#   spec.info in argocd/apps/app-dev.yaml
# Every commit of this script has "[skip ci]" in its title and the author
# BOT_NAME, so the pipeline's loop guard never builds it again.
#
# The token is never written to disk or into a URL: git asks GIT_ASKPASS (a
# tiny helper that prints the two environment variables) for the login.
set -euo pipefail

: "${REPO_URL:?REPO_URL is not set}"
IMAGES_FILE=charts/gitops-galaxy/values-dev-images.yaml
IU_FILE=argocd/image-updater/app-dev.yaml
APP_FILE=argocd/apps/app-dev.yaml
GITOPS_DIR="${GITOPS_DIR:-$PWD/.gitops}"     # own clone of main, separate from the build checkout

log() { echo "$*" >&2; }                     # progress to stderr; stdout carries the result

# Git login through GIT_ASKPASS: the helper is created per run and deleted at exit.
ASKPASS="$(mktemp)"
trap 'rm -f "$ASKPASS"' EXIT
cat > "$ASKPASS" <<'EOF'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "$GIT_USERNAME" ;;
  *)         printf '%s\n' "$GIT_PASSWORD" ;;
esac
EOF
chmod 700 "$ASKPASS"
export GIT_ASKPASS="$ASKPASS" GIT_TERMINAL_PROMPT=0

# fetch_main: newest main from Gitea into GITOPS_DIR (shallow - only the last commit).
fetch_main() {
  : "${GIT_USERNAME:?GIT_USERNAME is not set}" "${GIT_PASSWORD:?GIT_PASSWORD is not set}"
  if [[ ! -d "$GITOPS_DIR/.git" ]]; then
    git init --quiet "$GITOPS_DIR"
    git -C "$GITOPS_DIR" remote add origin "$REPO_URL"
  fi
  git -C "$GITOPS_DIR" fetch --quiet --depth 1 origin main
}

# show <path>: a file as it is on main (after fetch_main).
show() { git -C "$GITOPS_DIR" show "FETCH_HEAD:$1"; }

# yaml_get <python expression on d>: read one value from YAML on stdin.
yaml_get() { python3 -c 'import sys, yaml; d = yaml.safe_load(sys.stdin); r = eval(sys.argv[1]); print("\n".join(r) if isinstance(r, list) else r)' "$1"; }

line() {
  fetch_main
  # imageName "zeek14/galaxy-backend:~1.0" -> "1.0"
  show "$IU_FILE" | yaml_get 'd["spec"]["applicationRefs"][0]["images"][0]["imageName"].split(":~")[1]'
}

ignored() {
  fetch_main
  show "$IU_FILE" | yaml_get 'd["spec"]["applicationRefs"][0]["commonUpdateSettings"].get("ignoreTags") or []'
}

images() {
  fetch_main
  show "$IMAGES_FILE" | yaml_get '[d["backend"]["image"]["tag"] + " " + d["frontend"]["image"]["tag"]]'
}

# wait_images <want|!not> <seconds>: poll main every 5 s. Prints "<version> <commit>".
wait_images() {
  local want="$1" timeout="$2" start=$SECONDS tags commit b f
  while true; do
    if fetch_main 2>/dev/null; then
      tags="$(show "$IMAGES_FILE" | yaml_get '[d["backend"]["image"]["tag"] + " " + d["frontend"]["image"]["tag"]]')"
      commit="$(git -C "$GITOPS_DIR" rev-parse --short=7 FETCH_HEAD)"
      read -r b f <<<"$tags"
      if [[ "$b" == "$f" ]]; then
        if [[ "$want" == !* && "$b" != "${want#!}" ]] || [[ "$want" != !* && "$b" == "$want" ]]; then
          log "  $((SECONDS - start)) s  main $commit: backend $b, frontend $f - done"
          echo "$b $commit"
          return 0
        fi
      fi
      log "  $((SECONDS - start)) s  main $commit: backend $b, frontend $f - waiting for the Image Updater"
    else
      log "  $((SECONDS - start)) s  Gitea not reachable - trying again"
    fi
    (( SECONDS - start >= timeout )) && { log "TIMEOUT after $timeout s"; return 1; }
    sleep 5
  done
}

# set_info <file> <name> <value>: the "value:" line after "- name: <name>".
set_info() {
  local file="$1" name="$2" value="${3//[\"\\]/}"     # no quotes or backslashes in the value
  awk -v name="$name" -v value="$value" '
    found && /^[[:space:]]*value:/ { sub(/value:.*/, "value: \"" value "\""); found = 0; done = 1 }
    $0 ~ "- name: " name "$" { found = 1 }
    { print }
    END { if (!done) exit 1 }' "$file" > "$file.new" \
    || { rm -f "$file.new"; log "ERROR: '- name: $name' not found in $file"; return 1; }
  mv "$file.new" "$file"
}

# add_ignore <file> <version>: add the version as the first ignoreTags item.
add_ignore() {
  local file="$1" version="$2"
  awk -v v="$version" '
    /^[[:space:]]*ignoreTags:[[:space:]]*\[\][[:space:]]*$/ {
      ind = $0; sub(/ignoreTags.*/, "", ind)
      print ind "ignoreTags:"; print ind "  - \"" v "\""; done = 1; next }
    /^[[:space:]]*ignoreTags:[[:space:]]*$/ {
      print; ind = $0; sub(/ignoreTags.*/, "", ind)
      print ind "  - \"" v "\""; done = 1; next }
    { print }
    END { if (!done) exit 1 }' "$file" > "$file.new" \
    || { rm -f "$file.new"; log "ERROR: no 'ignoreTags:' line in $file"; return 1; }
  mv "$file.new" "$file"
}

# check_edits <build> <result> [version]: the edited files are valid YAML and
# hold exactly what was asked - a broken file is never pushed.
check_edits() {
  python3 - "$GITOPS_DIR" "$@" <<'PY'
import sys, yaml
d, build, result = sys.argv[1], sys.argv[2], sys.argv[3]
ignore = sys.argv[4] if len(sys.argv) > 4 else None
app = yaml.safe_load(open(f"{d}/argocd/apps/app-dev.yaml"))
info = {i["name"]: i["value"] for i in app["spec"]["info"]}
clean = lambda s: s.replace('"', "").replace("\\", "")
assert info["Pipeline build"] == clean(build), info
assert info["Pipeline result"] == clean(result), info
iu = yaml.safe_load(open(f"{d}/argocd/image-updater/app-dev.yaml"))
tags = iu["spec"]["applicationRefs"][0]["commonUpdateSettings"]["ignoreTags"] or []
assert all(isinstance(t, str) for t in tags), tags
if ignore:
    assert ignore in tags, tags
print("    edited files are valid YAML; ignoreTags =", tags)
PY
}

# record: one commit with the new spec.info (and the new ignored version),
# pushed to main. If someone pushed in between (the Image Updater), the push
# is rejected: fetch again, redo the edits on top, push again (max 3 times).
record() {
  local build="" result="" message="" ignore=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --build)   build="$2"; shift 2 ;;
      --result)  result="$2"; shift 2 ;;
      --message) message="$2"; shift 2 ;;
      --ignore)  ignore="$2"; shift 2 ;;
      *) log "unknown option $1"; return 2 ;;
    esac
  done
  [[ -n "$build" && -n "$result" && -n "$message" ]] || { log "record needs --build, --result and --message"; return 2; }
  : "${BOT_NAME:?BOT_NAME is not set}" "${BOT_EMAIL:?BOT_EMAIL is not set}"
  [[ "$message" == *"[skip ci]"* ]] || message="$message [skip ci]"

  local attempt
  for attempt in 1 2 3; do
    fetch_main
    git -C "$GITOPS_DIR" checkout --quiet --force -B main FETCH_HEAD
    set_info "$GITOPS_DIR/$APP_FILE" "Pipeline build" "$build"
    set_info "$GITOPS_DIR/$APP_FILE" "Pipeline result" "$result"
    if [[ -n "$ignore" ]]; then
      if grep -qxF "$ignore" <<<"$(show "$IU_FILE" | yaml_get 'd["spec"]["applicationRefs"][0]["commonUpdateSettings"].get("ignoreTags") or []')"; then
        log "    $ignore is already in ignoreTags"
      else
        add_ignore "$GITOPS_DIR/$IU_FILE" "$ignore"
      fi
    fi
    check_edits "$build" "$result" ${ignore:+"$ignore"} >&2
    git -C "$GITOPS_DIR" add "$APP_FILE" "$IU_FILE"
    if git -C "$GITOPS_DIR" diff --cached --quiet; then
      log "    nothing changed - no commit needed"
      return 0
    fi
    git -C "$GITOPS_DIR" -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" \
      commit --quiet -m "$message" -m "Jenkins build: $build" >&2
    git -C "$GITOPS_DIR" --no-pager show --stat --format='    commit %h  %an  %s' HEAD >&2
    if git -C "$GITOPS_DIR" push --quiet origin HEAD:main >&2; then
      log "    pushed to main: $(git -C "$GITOPS_DIR" rev-parse --short=7 HEAD)"
      git -C "$GITOPS_DIR" rev-parse HEAD
      return 0
    fi
    log "    push rejected (main moved on) - attempt $attempt of 3, trying again on top of the new main"
    sleep 2
  done
  log "ERROR: could not push to main after 3 attempts"
  return 1
}

cmd="${1:-}"; shift || true
case "$cmd" in
  line)        line ;;
  ignored)     ignored ;;
  images)      images ;;
  wait-images) wait_images "${1:?want}" "${2:?seconds}" ;;
  record)      record "$@" ;;
  *) log "usage: gitops.sh line|ignored|images|wait-images <want> <sec>|record ..."; exit 2 ;;
esac
