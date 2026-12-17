#!/usr/bin/env bash
# jenkins-lib.sh - shared helpers for the Jenkins demos (Jenkins REST API).
#
# Not run directly: loaded after lib.sh (and image-lib.sh) by
#   scripts/demo/jenkins-*.sh
# Runs on the WSL laptop. Talks to Jenkins through its Ingress
# (http://jenkins.192.168.0.122.nip.io) as user "admin"; the password is read
# from security/secrets/secrets.env (JENKINS_ADMIN_PASSWORD) into a temporary
# curl config file (mode 600, deleted at exit) - never on a command line.
#
# Helpers:
#   jenkins_login            prepare the login (call once)
#   jget <path>              GET  <JENKINS_URL><path>
#   jpost <path> [curl args] POST with the CSRF crumb Jenkins asks for
#   build_info <n>           JSON: number, result, building, displayName, description
#   last_build_number        number of the newest build (0 if none)
#   trigger_build [k=v ...]  start "Build with Parameters", print the build number
#   wait_build_for_commit <after> <sha> <sec>
#                            wait for the build (newer than <after>) whose change
#                            log lists commit <sha>, print its number
#   follow_build <n> <sec>   show the pipeline's ">>>" progress lines (stderr) until
#                            it ends; prints the result (SUCCESS, FAILURE, ...) on stdout
#   console <n>              the full console log of a build

# Shared settings, used by the scripts that load this file.
# shellcheck disable=SC2034
JENKINS_URL="http://jenkins.192.168.0.122.nip.io"
JOB=gitops-galaxy
JOB_PATH="/job/$JOB"

JENKINS_TMP="$(mktemp -d)"
trap 'rm -rf "$JENKINS_TMP"' EXIT

jenkins_login() {
  local env_file="$ROOT/security/secrets/secrets.env"
  [[ -f "$env_file" ]] || { echo "ERROR: $env_file not found"; return 1; }
  # Read the one value in a subshell: nothing else from secrets.env is loaded here.
  bash -c 'set -a; . "$1"; printf "user = \"admin:%s\"\n" "$JENKINS_ADMIN_PASSWORD"' _ "$env_file" > "$JENKINS_TMP/curl.cfg"
  chmod 600 "$JENKINS_TMP/curl.cfg"
}

# jget <path> [curl args...]
# -g (--globoff): the Jenkins JSON API uses [ ] and { } in its query
# ("?tree=jobs[name]", "{0,8}"). Without -g curl reads them as its own URL
# patterns and sends no request at all, so every check looked like "missing".
jget() {
  local path="$1"; shift
  curl -gsf -m 15 -K "$JENKINS_TMP/curl.cfg" -b "$JENKINS_TMP/cookies" -c "$JENKINS_TMP/cookies" "$@" "$JENKINS_URL$path"
}

# jpost <path> [curl args...]: Jenkins protects POST requests with a "crumb"
# (CSRF token) that belongs to the web session (cookie) it was issued in.
jpost() {
  local path="$1" crumb; shift
  crumb="$(jget /crumbIssuer/api/json | jq -r '.crumbRequestField + ":" + .crumb')"
  curl -gsf -m 30 -K "$JENKINS_TMP/curl.cfg" -b "$JENKINS_TMP/cookies" -c "$JENKINS_TMP/cookies" \
    -H "$crumb" -X POST "$@" "$JENKINS_URL$path"
}

build_info() { jget "$JOB_PATH/$1/api/json?tree=number,result,building,displayName,description,duration"; }

last_build_number() { jget "$JOB_PATH/api/json?tree=lastBuild[number]" | jq -r '.lastBuild.number // 0'; }

# trigger_build [NAME=value ...]: queue a build; Jenkins answers with the URL
# of the queue item, which gets the build number once the build starts.
trigger_build() {
  local args=() p queue n
  for p in "$@"; do args+=(--data-urlencode "$p"); done
  queue="$(jpost "$JOB_PATH/buildWithParameters" "${args[@]}" -D - -o /dev/null \
           | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')"
  [[ -n "$queue" ]] || { echo "ERROR: Jenkins did not queue the build" >&2; return 1; }
  for _ in $(seq 1 60); do
    n="$(curl -gsf -m 10 -K "$JENKINS_TMP/curl.cfg" "${queue%/}/api/json" | jq -r '.executable.number // empty' || true)"
    [[ -n "$n" ]] && { echo "$n"; return 0; }
    sleep 1
  done
  echo "ERROR: the queued build did not start within 60 s" >&2
  return 1
}

# The loop guard prints every new commit as "      <sha7>  <author>: <title>"
# at the very start of a build. Another build may come first (e.g. started by
# an earlier Image Updater commit), so the build is found by its commit.
wait_build_for_commit() {
  local after="$1" sha="${2:0:7}" timeout="$3" start=$SECONDS n i
  while (( SECONDS - start < timeout )); do
    n="$(last_build_number)"
    for ((i = after + 1; i <= n; i++)); do
      if console "$i" 2>/dev/null | grep -q "      $sha  "; then echo "$i"; return 0; fi
    done
    printf '  %3d s  waiting for the build of commit %s (newest build: #%s) - Jenkins polls Gitea once a minute\n' \
      $((SECONDS - start)) "$sha" "$n" >&2
    sleep 5
  done
  return 1
}

# follow_build <n> <seconds>: stream the console log (progressiveText) and show
# only the pipeline's own progress lines (">>>", PASS/FAIL, ROLLBACK).
follow_build() {
  local n="$1" timeout="$2" start=$SECONDS offset=0 headers size more
  while true; do
    headers="$JENKINS_TMP/headers"
    : > "$headers"
    jget "$JOB_PATH/$n/logText/progressiveText?start=$offset" -D "$headers" > "$JENKINS_TMP/chunk" || true
    # The sh steps run with "set -x": each 'echo ">>> ..."' also appears as
    # its trace line "+ echo '>>> ...'" (same text plus a trailing quote).
    # Only the printed line is shown - trace lines ("+ ", "++ ") are dropped.
    sed 's/\x1b\[[0-9;]*m//g' "$JENKINS_TMP/chunk" \
      | { grep -Ev '^(\[[^]]*\] )?\++ ' || true; } \
      | { grep -E '>>> |(^|\] )\s*(PASS|FAIL|TIMEOUT)|Finished: ' || true; } \
      | sed -E 's/^.*(>>> )/\1/' \
      | while IFS= read -r line; do printf '  %4d s  %s\n' $((SECONDS - start)) "$line" >&2; done
    size="$(tr -d '\r' < "$headers" | sed -n 's/^X-Text-Size: //Ip')"
    more="$(tr -d '\r' < "$headers" | sed -n 's/^X-More-Data: //Ip')"
    [[ -n "$size" ]] && offset="$size"
    if [[ "$more" != "true" ]] && [[ "$(build_info "$n" | jq -r .building)" == "false" ]]; then
      build_info "$n" | jq -r '.result'
      return 0
    fi
    (( SECONDS - start >= timeout )) && { echo "TIMEOUT"; return 1; }
    sleep 5
  done
}

console() { jget "$JOB_PATH/$1/consoleText"; }
