#!/usr/bin/env bash
# next-version.sh - the next free patch version for the pipeline's new images.
#
# Runs in the build pod's "tools" container (Jenkinsfile, stage "Prepare"):
#   bash ci/next-version.sh <line> <used-versions-file>...
#   bash ci/next-version.sh 1.0 registry-tags.txt ignored.txt      -> e.g. 1.0.8
#
# <line>   the version line the Image Updater follows ("~1.0" in
#          argocd/image-updater/app-dev.yaml -> "1.0"). The pipeline only makes
#          PATCH versions of that line: those are deployed automatically.
# files    every version that is already used, one per line:
#            - the X.Y.Z tags of both images on Docker Hub
#            - the ignoreTags list (a rolled-back version is never built again,
#              even if it is missing on Docker Hub)
# Prints <line>.<highest used patch + 1> (or <line>.0 when the line is empty).
# Anything that is not strict X.Y.Z (e.g. "latest", "ci-build-12") is skipped.
set -euo pipefail

line="${1:?usage: next-version.sh <X.Y> <file>...}"; shift
[[ "$line" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "ERROR: version line '$line' is not X.Y" >&2; exit 2; }
[[ $# -gt 0 ]] || { echo "usage: next-version.sh <X.Y> <file>..." >&2; exit 2; }

highest="$(cat "$@" | tr -d ' \r' | grep -E "^${line//./\\.}\.[0-9]+$" | sort -t. -k3,3n | tail -n 1 || true)"
if [[ -z "$highest" ]]; then
  next="$line.0"
  echo "no $line.x version used yet -> $next" >&2
else
  next="$line.$(( ${highest##*.} + 1 ))"
  echo "highest used $line.x version: $highest (Docker Hub tags + ignoreTags) -> next: $next" >&2
fi
echo "$next"
