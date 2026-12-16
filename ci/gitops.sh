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
#   bash ci/gitops.sh rollback --failed <version> --build <text> --result <text> --message <title> <tags-file>...
#        both image tags set to the rollback target (ci/rollback-target.sh).
#        Refuses to run unless <version> is ALREADY in ignoreTags on main.
#        Prints "<target>|<commit>|<new|none>|<author>":
#          new   this run committed the tags (<commit> = its commit)
#          none  main already had the target - no commit needed; <commit> and
#                <author> = the commit that last set the tags (e.g. the Image
#                Updater in the text-sort edge case, docs/build-log.md)
#
# A rollback is TWO commits, in this order (Jenkinsfile, rollback()):
#   1. record --ignore <version>   ignoreTags only (+ spec.info)
#   2. (ci/argocd.sh wait-ignored: the LIVE ImageUpdater ignores <version>)
#   3. rollback                    the image tags
# Reason: the Image Updater reads ignoreTags from the live ImageUpdater object,
# which ArgoCD applies up to ~35 s after the commit. Tags written before that
# would be overwritten with <version> again (it is still allowed then).
# Until step 3, Git still has <version> as tags, so the Image Updater has
# nothing to change.
#
# Who writes what (see argocd/image-updater/app-dev.yaml):
#   values-dev-images.yaml (the image tags)
#     forward updates: the Image Updater - never this script
#     rollbacks:       this script ("rollback"), and ONLY to the version the
#                      Image Updater itself would choose (ci/rollback-target.sh),
#                      so the Image Updater agrees and writes nothing back
#   ignoreTags in argocd/image-updater/app-dev.yaml: this script
#   spec.info in argocd/apps/app-dev.yaml:         this script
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
CI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # ci/ - for rollback-target.sh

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

# set_tags <file> <version>: both "tag:" lines of values-dev-images.yaml
# (backend + frontend) to <version>. Everything else in the file - the header
# comment, the repositories - stays as it is.
set_tags() {
  local file="$1" version="$2"
  awk -v v="$version" '
    /^[[:space:]]+tag:/ { sub(/tag:.*/, "tag: \"" v "\""); n++ }
    { print }
    END { if (n != 2) exit 1 }' "$file" > "$file.new" \
    || { rm -f "$file.new"; log "ERROR: expected exactly 2 'tag:' lines in $file"; return 1; }
  mv "$file.new" "$file"
}

# check_edits <build> <result> <ignore|""> <target|"">: the edited files are
# valid YAML and hold exactly what was asked - a broken file is never pushed.
check_edits() {
  python3 - "$GITOPS_DIR" "$@" <<'PY'
import sys, yaml
d, build, result, ignore, target = sys.argv[1:6]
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
msg = f"    edited files are valid YAML; ignoreTags = {tags}"
if target:
    img = yaml.safe_load(open(f"{d}/charts/gitops-galaxy/values-dev-images.yaml"))
    now = (img["backend"]["image"]["tag"], img["frontend"]["image"]["tag"])
    assert now == (target, target), now
    msg += f"; image tags = {target}"
print(msg)
PY
}

# publish: ONE commit with the edits below, pushed to main. If someone pushed
# in between (the Image Updater), the push is rejected: fetch again, redo the
# edits on top of the new main, push again (max 3 times). The edits:
#   always        spec.info "Pipeline build" / "Pipeline result" ($P_BUILD, $P_RESULT)
#   $P_IGNORE     (record) add this version to ignoreTags
#   $P_TAG_FILES  (rollback) set both image tags to the rollback target, which is
#                 worked out AGAIN on every attempt from ignoreTags on main
# Prints the commit on stdout that holds the result: the new commit, or the
# current main when there was nothing to commit.
P_BUILD="" P_RESULT="" P_MESSAGE="" P_IGNORE="" P_TARGET=""
P_TAG_FILES=()
publish() {
  [[ -n "$P_BUILD" && -n "$P_RESULT" && -n "$P_MESSAGE" ]] || { log "needs --build, --result and --message"; return 2; }
  : "${BOT_NAME:?BOT_NAME is not set}" "${BOT_EMAIL:?BOT_EMAIL is not set}"
  [[ "$P_MESSAGE" == *"[skip ci]"* ]] || P_MESSAGE="$P_MESSAGE [skip ci]"

  local attempt files=("$APP_FILE" "$IU_FILE")
  for attempt in 1 2 3; do
    fetch_main
    git -C "$GITOPS_DIR" checkout --quiet --force -B main FETCH_HEAD
    set_info "$GITOPS_DIR/$APP_FILE" "Pipeline build" "$P_BUILD"
    set_info "$GITOPS_DIR/$APP_FILE" "Pipeline result" "$P_RESULT"
    if [[ -n "$P_IGNORE" ]]; then
      if grep -qxF "$P_IGNORE" <<<"$(show "$IU_FILE" | yaml_get 'd["spec"]["applicationRefs"][0]["commonUpdateSettings"].get("ignoreTags") or []')"; then
        log "    $P_IGNORE is already in ignoreTags"
      else
        add_ignore "$GITOPS_DIR/$IU_FILE" "$P_IGNORE"
      fi
    fi
    if [[ ${#P_TAG_FILES[@]} -gt 0 ]]; then
      # The same rule as the Image Updater, read from the EDITED ImageUpdater
      # (with the failed version already ignored).
      P_TARGET="$(bash "$CI_DIR/rollback-target.sh" "$GITOPS_DIR/$IU_FILE" "${P_TAG_FILES[@]}")"
      set_tags "$GITOPS_DIR/$IMAGES_FILE" "$P_TARGET"
      files+=("$IMAGES_FILE")
    fi
    check_edits "$P_BUILD" "$P_RESULT" "${P_IGNORE:-$P_FAILED}" "$P_TARGET" >&2
    git -C "$GITOPS_DIR" add "${files[@]}"
    if git -C "$GITOPS_DIR" diff --cached --quiet; then
      log "    nothing changed - no commit needed"
      git -C "$GITOPS_DIR" rev-parse HEAD
      return 0
    fi
    git -C "$GITOPS_DIR" -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" \
      commit --quiet -m "$P_MESSAGE" -m "Jenkins build: $P_BUILD" >&2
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

# parse_opts: the shared options --build --result --message (+ --ignore/--failed).
P_FAILED=""
parse_opts() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --build)            P_BUILD="$2"; shift 2 ;;
      --result)           P_RESULT="$2"; shift 2 ;;
      --message)          P_MESSAGE="$2"; shift 2 ;;
      --ignore)           P_IGNORE="$2"; shift 2 ;;
      --failed)           P_FAILED="$2"; shift 2 ;;
      --*) log "unknown option $1"; return 2 ;;
      *)                  P_TAG_FILES+=("$1"); shift ;;
    esac
  done
}

# record: spec.info (+ an ignored version), no image tags.
record() {
  parse_opts "$@"
  [[ ${#P_TAG_FILES[@]} -eq 0 && -z "$P_FAILED" ]] || { log "record takes no tag files and no --failed (use rollback)"; return 2; }
  publish
}

# rollback: both image tags set to the rollback target (+ spec.info). The
# failed version must already be in ignoreTags on main (commit 1 of the
# rollback, see the header) - otherwise the order is wrong: stop.
rollback() {
  parse_opts "$@"
  [[ -n "$P_FAILED" && -z "$P_IGNORE" ]] || { log "rollback needs --failed <version> (and no --ignore)"; return 2; }
  [[ ${#P_TAG_FILES[@]} -gt 0 ]] || { log "rollback needs the Docker Hub tag files (one per image)"; return 2; }
  if ! grep -qxF "$P_FAILED" <<<"$(ignored)"; then
    log "ERROR: $P_FAILED is not in ignoreTags on main - commit it first (record --ignore $P_FAILED)"
    return 1
  fi
  local commit before tag_commit author
  commit="$(publish)"
  # publish ran in a subshell ($(...)), so read the target from the checkout it
  # left behind (= what is on main now), not from the old FETCH_HEAD.
  P_TARGET="$(yaml_get 'd["backend"]["image"]["tag"]' < "$GITOPS_DIR/$IMAGES_FILE")"
  before="$(git -C "$GITOPS_DIR" rev-parse FETCH_HEAD)"
  if [[ "$commit" != "$before" ]]; then
    echo "$P_TARGET|${commit:0:7}|new|$BOT_NAME"
    return 0
  fi
  # No commit: find who set the tags (the clone is shallow - fetch a little
  # history, only for this message).
  git -C "$GITOPS_DIR" fetch --quiet --depth 30 origin main 2>/dev/null || true
  tag_commit="$(git -C "$GITOPS_DIR" log -1 --format=%h FETCH_HEAD -- "$IMAGES_FILE" 2>/dev/null || true)"
  author="$(git -C "$GITOPS_DIR" log -1 --format=%an FETCH_HEAD -- "$IMAGES_FILE" 2>/dev/null || true)"
  log "    2/2: no commit needed - main already has $P_TARGET (commit ${tag_commit:-?} by ${author:-?})"
  echo "$P_TARGET|${tag_commit:-?}|none|${author:-?}"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  line)        line ;;
  ignored)     ignored ;;
  images)      images ;;
  wait-images) wait_images "${1:?want}" "${2:?seconds}" ;;
  record)      record "$@" ;;
  rollback)    rollback "$@" ;;
  *) log "usage: gitops.sh line|ignored|images|wait-images <want> <sec>|record ...|rollback ..."; exit 2 ;;
esac
