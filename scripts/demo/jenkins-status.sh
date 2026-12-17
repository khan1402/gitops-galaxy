#!/usr/bin/env bash
# jenkins-status.sh - review demo: Jenkins runs, the GitOps job and its credentials exist.
#
# Runs on the WSL laptop, with kubectl and the argocd CLI connected to the
# cluster, and JENKINS_ADMIN_PASSWORD in security/secrets/secrets.env:
#   bash scripts/demo/jenkins-status.sh
# Read-only (one POST: Jenkins' own Jenkinsfile linter, which changes nothing).
#
# Shows and checks:
#   - the Jenkins pod is ready, the UI answers through the Ingress
#   - the job "gitops-galaxy": parameters DEMO_BROKEN, PROMOTE_TO_PROD, PROMOTE_VERSION,
#     DEMO_FAIL_STAGING with their defaults, SCM polling every minute,
#     Jenkinsfile loaded with a full checkout (lightweight=false, loop guard)
#   - the Jenkinsfile in this checkout passes Jenkins' declarative linter
#   - the credentials exist (IDs only, never values) and the Secrets they are
#     read from have the expected keys (key NAMES only)
#   - the ArgoCD user ci exists, has a token, and its RBAC allows get/sync on
#     app-dev but nothing else
#   - the build pods have NO Kubernetes rights (Jenkins never deploys with kubectl)
#   - the last builds with result and description
# Finishes in about 15 s.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=jenkins-lib.sh
. "$(dirname "$0")/jenkins-lib.sh"
need kubectl argocd curl jq
cd "$ROOT"
jenkins_login

step "Jenkins controller (namespace cicd)"
ready="$(kubectl get statefulset jenkins -n cicd -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' || true)"
verify "StatefulSet jenkins ready ($ready)" test "$ready" = "1/1"
code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$JENKINS_URL/login" || true)"
verify "UI answers through the Ingress: $JENKINS_URL/login -> HTTP $code" test "$code" = "200"
who="$(jget /whoAmI/api/json | jq -r '.name' || true)"
verify "REST API login as admin works (whoAmI: ${who:-none})" test "$who" = "admin"

step "Job $JOB (Job DSL in manifests/cicd/jenkins-casc.yaml)"
job="$(jget "$JOB_PATH/api/json?tree=name,buildable,property[parameterDefinitions[name,defaultParameterValue[value]]]" || true)"
verify "job $JOB exists and can be built" test "$(jq -r '.buildable' <<<"$job")" = "true"
# The parameters and their defaults (step 5e added three; a JCasC change is
# only applied after a Jenkins restart - a missing one means: restart Jenkins).
for p in DEMO_BROKEN=false PROMOTE_TO_PROD=true PROMOTE_VERSION= DEMO_FAIL_STAGING=false; do
  param="$(jq -r --arg n "${p%%=*}" '[.property[]?.parameterDefinitions[]? | select(.name == $n)] | if length == 0 then "missing" else (.[0].defaultParameterValue.value | tostring) end' <<<"$job" 2>/dev/null || echo missing)"
  verify "parameter ${p%%=*} exists, default '${p#*=}' (got: '$param')" test "$param" = "${p#*=}"
done
config="$(jget "$JOB_PATH/config.xml" || true)"
spec="$(sed -n '/SCMTrigger/,/<\/hudson.triggers.SCMTrigger>/ s/.*<spec>\(.*\)<\/spec>.*/\1/p' <<<"$config")"
verify "trigger: SCM polling '${spec:-none}' (every minute)" test "$spec" = "* * * * *"
verify "Jenkinsfile loaded with a full checkout (lightweight=false: change log for the loop guard)" \
  grep -q '<lightweight>false</lightweight>' <<<"$config"

step "Jenkinsfile of this checkout: Jenkins' declarative linter"
lint="$(jpost /pipeline-model-converter/validate --data-urlencode "jenkinsfile@$ROOT/Jenkinsfile" || true)"
echo "$lint"
verify "Jenkinsfile successfully validated" grep -q "successfully validated" <<<"$lint"

step "Credentials (IDs only - values are never shown)"
ids="$(jget '/credentials/store/system/domain/_/api/json?tree=credentials[id,description]' \
       | jq -r '.credentials[] | "\(.id)\t\(.description)"' || true)"
while IFS= read -r line; do echo "  $line"; done <<<"$ids"
for id in gitea gitea-write argocd-ci-token slack-webhook; do
  verify "credential '$id' exists" grep -q "^$id"$'\t' <<<"$ids"
done
keys="$(kubectl get secret jenkins-secrets -n cicd -o json | jq -r '.data | keys | join(" ")' || true)"
echo "  Secret cicd/jenkins-secrets keys: $keys"
verify "jenkins-secrets has JENKINS_GIT_WRITE_TOKEN" grep -qw JENKINS_GIT_WRITE_TOKEN <<<"$keys"
keys="$(kubectl get secret jenkins-argocd-token -n cicd -o json 2>/dev/null | jq -r '.data | keys | join(" ")' || true)"
echo "  Secret cicd/jenkins-argocd-token keys: ${keys:-MISSING - run scripts/create-ci-token.sh}"
verify "jenkins-argocd-token has ARGOCD_CI_TOKEN" grep -qw ARGOCD_CI_TOKEN <<<"$keys"
verify "Secret cicd/dockerhub-push exists (Kaniko pulls, crane pushes)" kubectl get secret dockerhub-push -n cicd -o name

step "ArgoCD user ci (Jenkins): account, token, RBAC"
acc="$(kubectl get configmap argocd-cm -n argocd -o jsonpath='{.data.accounts\.ci}' || true)"
verify "argocd-cm: accounts.ci = '${acc:-missing}' (API key only, no UI login)" test "$acc" = "apiKey"
tokens="$(kubectl get secret argocd-secret -n argocd -o json | jq -r '.data["accounts.ci.tokens"] // empty | @base64d | fromjson | map(.id) | join(",")' || true)"
verify "ci has a token (ids: ${tokens:-none})" grep -qw jenkins <<<"$tokens"
rbac() { argocd admin settings rbac can ci "$1" applications "$2" --namespace argocd 2>/dev/null | tail -n 1; }
verify "ci may sync gitops-galaxy/app-dev"      test "$(rbac sync gitops-galaxy/app-dev)" = "Yes"
verify "ci may get bootstrap/root (refresh)"     test "$(rbac get bootstrap/root)" = "Yes"
verify "ci may NOT update gitops-galaxy/app-dev" test "$(rbac update gitops-galaxy/app-dev)" = "No"
verify "ci may NOT delete gitops-galaxy/app-dev" test "$(rbac delete gitops-galaxy/app-dev)" = "No"
verify "ci may NOT sync platform/database"       test "$(rbac sync platform/database)" = "No"

step "Build pods have no Kubernetes rights (no kubectl deploys)"
can_i() { kubectl auth can-i "$@" --as=system:serviceaccount:cicd:jenkins-agent 2>/dev/null || true; }
verify "jenkins-agent may NOT patch deployments in app-dev"  test "$(can_i patch deployments -n app-dev)" = "no"
verify "jenkins-agent may NOT list pods in cicd"             test "$(can_i list pods -n cicd)" = "no"
sa="$(kubectl get serviceaccount jenkins-agent -n cicd -o jsonpath='{.automountServiceAccountToken}' || true)"
verify "jenkins-agent gets no API token in its pods (automountServiceAccountToken=$sa)" test "$sa" = "false"

step "Last builds"
jget "$JOB_PATH/api/json?tree=builds[number,result,building,displayName,description]{0,8}" \
  | jq -r '.builds[] | "  \(.displayName)\t\(if .building then "RUNNING" else .result end)\t\(.description // "")"' || true

finish
