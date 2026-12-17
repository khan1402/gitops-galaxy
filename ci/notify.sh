#!/usr/bin/env bash
# notify.sh - post a pipeline result to Slack (#deployments).
#
#   NOTIFY_STATUS=SUCCESS NOTIFY_TEXT="Version 1.0.8 is live" bash ci/notify.sh
#
# Runs in the build pod's "tools" container (Jenkinsfile, post section of the
# stage "CI/CD"), in the workspace (git, python3 and curl are installed there).
# NOTIFY_STATUS: SUCCESS | BLOCKED | ROLLED_BACK | ROLLBACK_FAILED       (dev / the build)
#                PROMOTE_ROLLED_BACK | PROMOTE_BLOCKED | PROMOTE_ROLLBACK_FAILED (staging/prod)
# NOTIFY_STAGE (optional): the failed stage, e.g. "Promote to staging" - named in the title.
# NOTIFY_DEMO  (optional): the DEMO parameter of the build - the title starts with "DEMO".
# Needs SLACK_WEBHOOK_URL - Jenkins provides it from the 'slack-webhook' credential.
# The "Version" field comes from VERSION (set by the pipeline in stage "Prepare").
#
# Never fails the build: a Slack outage must not break a deployment.
set -uo pipefail

: "${SLACK_WEBHOOK_URL:?SLACK_WEBHOOK_URL is not set}"

case "${NOTIFY_STATUS:-}" in
  SUCCESS)         color="#2eb886"; title=":white_check_mark: Deployed" ;;
  BLOCKED)         color="#d00000"; title=":no_entry: Blocked - nothing was deployed" ;;
  ROLLED_BACK)     color="#f2a900"; title=":warning: Deploy failed - automatically rolled back" ;;
  ROLLBACK_FAILED) color="#d00000"; title=":rotating_light: Deploy AND rollback failed - manual action needed" ;;
  PROMOTE_ROLLED_BACK)     color="#f2a900"; title=":warning: Stage \"${NOTIFY_STAGE:-promotion}\" failed - that environment rolled back" ;;
  PROMOTE_BLOCKED)         color="#d00000"; title=":no_entry: Stage \"${NOTIFY_STAGE:-Prepare}\" stopped the promotion - nothing was changed" ;;
  PROMOTE_ROLLBACK_FAILED) color="#d00000"; title=":rotating_light: Stage \"${NOTIFY_STAGE:-promotion}\" failed AND its rollback failed - manual action needed" ;;
  *)               color="#808080"; title="${NOTIFY_STATUS:-Pipeline result}" ;;
esac

[[ -n "${NOTIFY_DEMO:-}" ]] && title="DEMO ($NOTIFY_DEMO) - $title"
export NOTIFY_COLOR="$color" NOTIFY_TITLE="$title"
NOTIFY_COMMIT="$(git log -1 --format='%h %s (%an)' 2>/dev/null || echo unknown)"
export NOTIFY_COMMIT

# Build the JSON with Python, so quotes or special characters in commit
# messages can never break the message.
payload="$(python3 - <<'PY'
import json, os

def esc(text):
    # Slack treats & < > as control characters.
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

env = os.environ.get
build = f"<{env('BUILD_URL', '')}|{env('JOB_NAME', 'job')} #{env('BUILD_NUMBER', '?')}>"
print(json.dumps({
    "text": env("NOTIFY_TITLE"),
    "attachments": [{
        "color": env("NOTIFY_COLOR"),
        "title": env("NOTIFY_TITLE"),
        "text": esc(env("NOTIFY_TEXT", "")),
        "fields": [
            {"title": "Build", "value": build, "short": True},
            {"title": "Version", "value": env("VERSION", "-") or "-", "short": True},
            {"title": "Commit", "value": esc(env("NOTIFY_COMMIT", "")), "short": False},
        ],
        "footer": "Jenkins - GitOps Galaxy",
    }],
}))
PY
)"

# --retry: a short network or DNS hiccup gets 3 more tries, 5 s apart.
code="$(curl -sS -m 10 --retry 3 --retry-delay 5 --retry-all-errors -o /dev/null -w '%{http_code}' -X POST \
     -H 'Content-Type: application/json' --data "$payload" "$SLACK_WEBHOOK_URL" || true)"
if [[ "$code" == "200" ]]; then
  echo "Slack notification sent: ${NOTIFY_STATUS:-}"
else
  echo "Slack notification FAILED (ignored - the build result is not affected)"
fi
exit 0
