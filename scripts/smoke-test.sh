#!/usr/bin/env bash
# smoke-test.sh - check the live app through the Ingress after a deploy.
#
#   bash scripts/smoke-test.sh <url> <expected-version> [requests]
#   SMOKE_HOST=app-dev.192.168.0.122.nip.io \
#     bash scripts/smoke-test.sh http://ingress-nginx-controller.ingress-nginx.svc.cluster.local/ 1.0.8
#
# Runs in the Jenkins build pod ("tools" container, stage "Health check") or on
# the WSL laptop with the public URL. SMOKE_HOST (optional) is sent as the
# Host header: the Ingress chooses the app by host name, so a request to the
# ingress controller's in-cluster Service reaches app-dev only with it.
#
# Passes only if EVERY request:
#   - returns HTTP 200
#   - shows "Frontend <version>"  (the new frontend image is running)
#   - shows "Backend <version>"   (the new backend answers the frontend)
# and the answers came from at least 2 different frontend pods (load balancing).
# The page shows the pod that answered: "Responding server: <strong>frontend-...</strong>"
#
# Sends at least [requests] (default 6). Right after a rollout, ingress-nginx
# needs a few seconds to add the newest pod to its list, so if only one pod
# has answered by then, it keeps going (1 request per second) until a second
# pod answers - up to MAX_REQUESTS. Only then is it a real failure.
set -euo pipefail

URL="${1:?usage: smoke-test.sh <url> <expected-version> [requests]}"
VERSION="${2:?usage: smoke-test.sh <url> <expected-version> [requests]}"
REQUESTS="${3:-6}"
MAX_REQUESTS=30
HOST_HEADER=()
[[ -n "${SMOKE_HOST:-}" ]] && HOST_HEADER=(-H "Host: $SMOKE_HOST")

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*"; exit 1; }

echo "Smoke test: at least ${REQUESTS} requests to ${URL}${SMOKE_HOST:+ (Host: $SMOKE_HOST)}, expecting version ${VERSION}"
pods=()
unique=0
for i in $(seq 1 "$MAX_REQUESTS"); do
  code="$(curl -s -m 10 "${HOST_HEADER[@]}" -o "$TMP/body" -w '%{http_code}' "$URL" || true)"
  pod="$(sed -n 's/.*Responding server: <strong>\([^<]*\)<\/strong>.*/\1/p' "$TMP/body" | head -1)"

  [[ "$code" == "200" ]]                     || fail "request $i: HTTP ${code:-none} (pod ${pod:-?})"
  grep -q "Frontend ${VERSION}" "$TMP/body"  || fail "request $i: frontend is not version ${VERSION} (pod ${pod:-?})"
  grep -q "Backend ${VERSION}" "$TMP/body"   || fail "request $i: backend is not version ${VERSION} (pod ${pod:-?})"

  echo "  request $i OK  (served by ${pod})"
  pods+=("$pod")
  unique="$(printf '%s\n' "${pods[@]}" | sort -u | wc -l)"

  if (( i >= REQUESTS )); then
    (( unique >= 2 )) && break
    (( i == REQUESTS )) && echo "  only one pod so far - waiting for the second pod to join the load balancer..."
  fi
  sleep 1
done

(( unique >= 2 )) || fail "all ${#pods[@]} requests went to one frontend pod - load balancing is not working"

echo "PASS: version ${VERSION} is live, served by ${unique} frontend pods (${#pods[@]} requests)"
