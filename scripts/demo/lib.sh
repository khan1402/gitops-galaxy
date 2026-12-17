#!/usr/bin/env bash
# lib.sh - shared helpers for the demo scripts in scripts/demo/.
#
# Not run directly: every demo script loads it with
#   . "$(dirname "$0")/lib.sh"
# Runs wherever the demo runs (the WSL laptop, with kubectl / helm / argocd
# connected to the cluster).
#
# Gives every demo the same output style:
#   step "text"   - a numbered heading for the next part of the demo
#   run cmd ...   - print a command, then run it (the reviewer sees what runs);
#                   a failure is shown but does not stop the demo
#   check RC "x"  - record one PASS/FAIL check (RC = 0 means pass)
#   verify "x" cmd ... - run cmd and record PASS/FAIL from its exit code
#   wait_synced_healthy APP [SEC] - wait (default 60 s) until an ArgoCD Application
#                  is Synced/Healthy; prints its last state
#   finish        - print the summary and the time taken; exit 1 if any check failed
# Every demo must finish in 60 s or less; finish prints a warning if it did not.
# A demo that waits for something slower than 60 s by design (e.g. the
# kubelet's Secret volume sync in secret-rotation.sh) sets DEMO_TARGET_SECONDS
# to its own, stated target.

# Paths every demo needs: the repo root and the chart.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export ROOT
export CHART="$ROOT/charts/gitops-galaxy"

DEMO_START=$SECONDS
DEMO_STEP=0
DEMO_FAILED=0
DEMO_CHECKS=()

# Colours only when the output is a terminal (not in a log file).
if [[ -t 1 ]]; then
  C_GREEN=$'\e[32m'; C_RED=$'\e[31m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
else
  C_GREEN=""; C_RED=""; C_BOLD=""; C_DIM=""; C_OFF=""
fi

step() {
  DEMO_STEP=$((DEMO_STEP + 1))
  printf '\n%s== %d. %s%s\n' "$C_BOLD" "$DEMO_STEP" "$*" "$C_OFF"
}

# A failing command does not stop the demo: its error is shown and the
# PASS/FAIL checks decide the result.
run() {
  printf '%s$ %s%s\n' "$C_DIM" "$*" "$C_OFF"
  "$@" || echo "(exit code $?)"
}

# check <exit-code> <description>
check() {
  local rc="$1"; shift
  if [[ "$rc" -eq 0 ]]; then
    printf '%sPASS%s  %s\n' "$C_GREEN" "$C_OFF" "$*"
    DEMO_CHECKS+=("PASS  $*")
  else
    printf '%sFAIL%s  %s\n' "$C_RED" "$C_OFF" "$*"
    DEMO_CHECKS+=("FAIL  $*")
    DEMO_FAILED=1
  fi
}

# verify <description> <cmd> [args...]: run a command and record PASS if it
# exits 0, FAIL otherwise. Safe under "set -e" (the failure is caught here).
verify() {
  local desc="$1"; shift
  if "$@"; then check 0 "$desc"; else check 1 "$desc"; fi
}

# wait_synced_healthy <app> [seconds]: wait until the ArgoCD Application is
# Synced/Healthy (default max 60 s) and print its last "sync/health" state.
# Used as the start check of demos: right after an earlier demo the rollout
# may still be settling (Progressing), which is not a failure of this demo.
# DEMO_SYNC_WAIT overrides the default (here and in the demos' other "wait
# until it settles" loops) - only for validate.sh's offline test, where
# nothing ever settles.
wait_synced_healthy() {
  local app="$1" timeout="${2:-${DEMO_SYNC_WAIT:-60}}" start=$SECONDS state
  while true; do
    state="$(kubectl get application "$app" -n argocd -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
    if [[ "$state" == "Synced/Healthy" ]] || (( SECONDS - start >= timeout )); then
      echo "$state"
      return 0
    fi
    printf '  %2d s  %s is %s - waiting (max %d s)\n' $((SECONDS - start)) "$app" "${state:-unknown}" "$timeout" >&2
    sleep 3
  done
}

# newest_pod <namespace> <label-selector>: name of the newest pod that is not
# shutting down. Right after a rollout an old pod can still be terminating;
# reading from it would show old values.
newest_pod() {
  kubectl get pods -n "$1" -l "$2" --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' \
    | awk 'NF == 1 {name = $1} END {print name}'
}

# page_versions <url>: the "Frontend X · Backend Y" line of the app page -
# what a user really gets through the Ingress. One request can come back empty
# for a moment (a dropped connection, a pod that is just being replaced), so it
# tries up to 3 times, 2 s apart, and is empty only if all 3 tries fail.
page_versions() {
  local try line=""
  for try in 1 2 3; do
    line="$(curl -s -m 5 "$1" | grep -o 'Frontend [^<]*' | head -1 | sed 's/[[:space:]]*$//' || true)"
    if [[ -n "$line" ]]; then break; fi
    if (( try < 3 )); then sleep 2; fi
  done
  echo "$line"
}

# need <tool> ...: stop early with a clear message if a CLI tool is missing.
need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
  done
}

finish() {
  local took=$((SECONDS - DEMO_START)) line
  printf '\n%s== Summary (%d s)%s\n' "$C_BOLD" "$took" "$C_OFF"
  for line in "${DEMO_CHECKS[@]}"; do echo "  $line"; done
  (( took > ${DEMO_TARGET_SECONDS:-60} )) && echo "  NOTE: took longer than the ${DEMO_TARGET_SECONDS:-60} s target"
  if [[ "$DEMO_FAILED" -eq 0 ]]; then
    printf '%sRESULT: PASS%s\n' "$C_GREEN" "$C_OFF"
  else
    printf '%sRESULT: FAIL%s\n' "$C_RED" "$C_OFF"
    exit 1
  fi
}
