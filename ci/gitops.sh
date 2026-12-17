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
#   bash ci/gitops.sh images [env]              "<backend tag> <frontend tag>" on main (default env: dev)
#   bash ci/gitops.sh wait-images <want> <sec>  wait until both tags on main are <want>
#   bash ci/gitops.sh wait-images '!<v>' <sec>  wait until both tags are the same and NOT <v>
#   bash ci/gitops.sh record [--env <env>] --build <text> --result <text> --message <title> [--ignore <version>]
#        spec.info of app-<env> (default dev); --ignore only for dev
#   bash ci/gitops.sh rollback --failed <version> --build <text> --result <text> --message <title> <tags-file>...
#        both image tags set to the rollback target (ci/rollback-target.sh).
#        Refuses to run unless <version> is ALREADY in ignoreTags on main.
#        Prints "<target>|<commit>|<new|none>|<author>":
#          new   this run committed the tags (<commit> = its commit)
#          none  main already had the target - no commit needed; <commit> and
#                <author> = the commit that last set the tags (e.g. the Image
#                Updater in the text-sort edge case, docs/build-log.md)
#   bash ci/gitops.sh promote --env staging|prod --version <v> --build <text> --result <text> --message <title>
#        PROMOTION (step 5e): both tags in values-<env>-images.yaml = <v>, plus
#        spec.info of app-<env>, in ONE commit. Refuses (exit 1, nothing
#        written) unless the SOURCE environment passed <v> - on main:
#          staging <- dev, prod <- staging
#          both tags in values-<source>-images.yaml are <v>, and app-<source>'s
#          "Pipeline result" says the pipeline checked <v> there:
#          "SUCCESS: <v> live..." or "... rolled back to <v>"
#        Prints "<previous>|<commit>": the version the environment had before
#        (= <v> when it already had it: nothing to roll back to).
#   bash ci/gitops.sh restore --env staging|prod --to <previous> --failed <v> --build ... --result ... --message ...
#        rollback of a failed promotion: both tags back to <previous> (+ spec.info),
#        one plain commit - the Image Updater is not involved (it only manages dev).
#        Refuses unless the environment has <v> (or already <previous>) on main.
#        Prints "<previous>|<commit>|new|none".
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
#   values-staging-images.yaml, values-prod-images.yaml: this script ONLY
#                    ("promote", "restore") - nobody else, not the Image Updater
#   spec.info in argocd/apps/app-staging.yaml, app-prod.yaml: this script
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
IU_FILE=argocd/image-updater/app-dev.yaml   # the Image Updater - dev only
# set_env <dev|staging|prod>: the two files of one environment.
set_env() {
  case "$1" in
    dev|staging|prod) ;;
    *) echo "unknown environment '$1' (dev, staging or prod)" >&2; return 2 ;;
  esac
  ENV_NAME="$1"
  IMAGES_FILE="charts/gitops-galaxy/values-$1-images.yaml"
  APP_FILE="argocd/apps/app-$1.yaml"
}
set_env dev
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

# tags_of <images file> [ref]: "<backend tag> <frontend tag>" of that file on main.
tags_of() { show "$1" | yaml_get '[d["backend"]["image"]["tag"] + " " + d["frontend"]["image"]["tag"]]'; }

images() {
  set_env "${1:-dev}"
  fetch_main
  tags_of "$IMAGES_FILE"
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

# check_edits <build> <result> <ignore|""> <target|"">: the edited files of
# the environment (APP_FILE, IMAGES_FILE; dev: also the ImageUpdater) are
# valid YAML and hold exactly what was asked - a broken file is never pushed.
check_edits() {
  python3 - "$GITOPS_DIR" "$ENV_NAME" "$APP_FILE" "$IMAGES_FILE" "$@" <<'PY'
import sys, yaml
d, env, app_file, images_file, build, result, ignore, target = sys.argv[1:9]
app = yaml.safe_load(open(f"{d}/{app_file}"))
assert app["metadata"]["name"] == f"app-{env}", app["metadata"]["name"]
info = {i["name"]: i["value"] for i in app["spec"]["info"]}
clean = lambda s: s.replace('"', "").replace("\\", "")
assert info["Pipeline build"] == clean(build), info
assert info["Pipeline result"] == clean(result), info
msg = f"    edited files are valid YAML (app-{env})"
if env == "dev":
    iu = yaml.safe_load(open(f"{d}/argocd/image-updater/app-dev.yaml"))
    tags = iu["spec"]["applicationRefs"][0]["commonUpdateSettings"]["ignoreTags"] or []
    assert all(isinstance(t, str) for t in tags), tags
    if ignore:
        assert ignore in tags, tags
    msg += f"; ignoreTags = {tags}"
if target:
    img = yaml.safe_load(open(f"{d}/{images_file}"))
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
#   $P_SET_TAGS   (promote, restore) set both image tags to exactly this version
#   $P_GATE       (promote, restore) a check run on every attempt against the
#                 newest main BEFORE any edit; if it fails, nothing is written
# Prints the commit on stdout that holds the result: the new commit, or the
# current main when there was nothing to commit.
P_BUILD="" P_RESULT="" P_MESSAGE="" P_IGNORE="" P_TARGET="" P_SET_TAGS="" P_GATE=""
P_TAG_FILES=()
publish() {
  [[ -n "$P_BUILD" && -n "$P_RESULT" && -n "$P_MESSAGE" ]] || { log "needs --build, --result and --message"; return 2; }
  : "${BOT_NAME:?BOT_NAME is not set}" "${BOT_EMAIL:?BOT_EMAIL is not set}"
  [[ "$P_MESSAGE" == *"[skip ci]"* ]] || P_MESSAGE="$P_MESSAGE [skip ci]"

  # dev: the ImageUpdater file too (ignoreTags); staging/prod: never.
  local attempt files=("$APP_FILE")
  [[ "$ENV_NAME" == dev ]] && files+=("$IU_FILE")
  for attempt in 1 2 3; do
    fetch_main
    git -C "$GITOPS_DIR" checkout --quiet --force -B main FETCH_HEAD
    if [[ -n "$P_GATE" ]]; then "$P_GATE" || return 1; fi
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
    if [[ -n "$P_SET_TAGS" ]]; then
      P_TARGET="$P_SET_TAGS"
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

# parse_opts: the shared options --build --result --message (+ --env, --ignore,
# --failed, --version, --to).
P_FAILED="" P_VERSION="" P_TO=""
parse_opts() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env)              set_env "$2" || return 2; shift 2 ;;
      --version)          P_VERSION="$2"; shift 2 ;;
      --to)               P_TO="$2"; shift 2 ;;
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
  [[ ${#P_TAG_FILES[@]} -eq 0 && -z "$P_FAILED$P_VERSION$P_TO" ]] || { log "record takes no tag files, --failed, --version or --to"; return 2; }
  [[ -z "$P_IGNORE" || "$ENV_NAME" == dev ]] || { log "--ignore is for dev only (ignoreTags belong to the Image Updater)"; return 2; }
  publish
}

# rollback: both image tags set to the rollback target (+ spec.info). The
# failed version must already be in ignoreTags on main (commit 1 of the
# rollback, see the header) - otherwise the order is wrong: stop.
rollback() {
  parse_opts "$@"
  [[ -n "$P_FAILED" && -z "$P_IGNORE$P_VERSION$P_TO" ]] || { log "rollback needs --failed <version> (and no --ignore/--version/--to)"; return 2; }
  [[ "$ENV_NAME" == dev ]] || { log "rollback is for dev (Image Updater); use restore for staging/prod"; return 2; }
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

# --- Promotion (step 5e): staging <- dev, prod <- staging --------------------

is_semver() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# source_of <env>: where a version must have passed before it may enter <env>.
source_of() { case "$1" in staging) echo dev ;; prod) echo staging ;; *) return 1 ;; esac; }

# info_of <app file> <name>: one spec.info value of an Application file on main.
info_of() { show "$1" | python3 -c 'import sys, yaml; print({i["name"]: i["value"] for i in yaml.safe_load(sys.stdin)["spec"]["info"]}[sys.argv[1]])' "$2"; }

# gate_promote (publish runs it against the newest main): the SOURCE
# environment has P_VERSION as both tags, and its "Pipeline result" says the
# pipeline checked P_VERSION there (deploy + health check passed):
#   "SUCCESS: <v> live..."     the normal path
#   "... rolled back to <v>"   a rollback deployed <v> and its health check passed
gate_promote() {
  local src tags result
  src="$(source_of "$ENV_NAME")"
  tags="$(tags_of "charts/gitops-galaxy/values-$src-images.yaml")"
  result="$(info_of "argocd/apps/app-$src.yaml" "Pipeline result")"
  if [[ "$tags" != "$P_VERSION $P_VERSION" ]]; then
    log "REFUSED: $P_VERSION has not passed $src - values-$src-images.yaml on main has '$tags'"
    return 1
  fi
  if [[ "$result" != "SUCCESS: $P_VERSION live"* && "$result" != *" rolled back to $P_VERSION" ]]; then
    log "REFUSED: $P_VERSION has not passed $src - app-$src \"Pipeline result\" is '$result'"
    return 1
  fi
  log "    gate: $src runs $P_VERSION on main and passed it ('$result')"
}

# gate_restore: the environment still has the failed version (or already the
# previous one - then nothing changes). Anything else: someone else changed it.
gate_restore() {
  local tags
  tags="$(tags_of "$IMAGES_FILE")"
  if [[ "$tags" != "$P_FAILED $P_FAILED" && "$tags" != "$P_TO $P_TO" ]]; then
    log "REFUSED: values-$ENV_NAME-images.yaml on main has '$tags', not the failed $P_FAILED - not overwriting it"
    return 1
  fi
}

promote() {
  parse_opts "$@"
  [[ "$ENV_NAME" == staging || "$ENV_NAME" == prod ]] || { log "promote needs --env staging or --env prod"; return 2; }
  is_semver "$P_VERSION" || { log "promote needs --version X.Y.Z (got '$P_VERSION')"; return 2; }
  [[ -z "$P_IGNORE$P_FAILED$P_TO" && ${#P_TAG_FILES[@]} -eq 0 ]] || { log "promote takes only --env --version --build --result --message"; return 2; }
  P_SET_TAGS="$P_VERSION" P_GATE=gate_promote
  local commit previous
  commit="$(publish)"
  # The tags BEFORE this run: main as fetched by publish's last attempt.
  previous="$(git -C "$GITOPS_DIR" show "FETCH_HEAD:$IMAGES_FILE" | yaml_get 'd["backend"]["image"]["tag"]')"
  echo "$previous|${commit:0:7}"
}

restore() {
  parse_opts "$@"
  [[ "$ENV_NAME" == staging || "$ENV_NAME" == prod ]] || { log "restore needs --env staging or --env prod (dev: rollback)"; return 2; }
  { is_semver "$P_TO" && is_semver "$P_FAILED"; } || { log "restore needs --to X.Y.Z and --failed X.Y.Z"; return 2; }
  [[ "$P_TO" != "$P_FAILED" ]] || { log "restore: --to and --failed are the same version"; return 2; }
  P_SET_TAGS="$P_TO" P_GATE=gate_restore
  local commit
  commit="$(publish)"
  if [[ "$(git -C "$GITOPS_DIR" show "FETCH_HEAD:$IMAGES_FILE" | yaml_get 'd["backend"]["image"]["tag"]')" == "$P_TO" ]]; then
    echo "$P_TO|${commit:0:7}|none"
  else
    echo "$P_TO|${commit:0:7}|new"
  fi
}

cmd="${1:-}"; shift || true
case "$cmd" in
  line)        line ;;
  ignored)     ignored ;;
  images)      images "${1:-dev}" ;;
  wait-images) wait_images "${1:?want}" "${2:?seconds}" ;;
  record)      record "$@" ;;
  rollback)    rollback "$@" ;;
  promote)     promote "$@" ;;
  restore)     restore "$@" ;;
  *) log "usage: gitops.sh line|ignored|images [env]|wait-images <want> <sec>|record ...|rollback ...|promote ...|restore ..."; exit 2 ;;
esac
