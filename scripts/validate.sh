#!/usr/bin/env bash
# validate.sh - check everything built so far, without changing anything.
#
# Runs on the WSL laptop, from any folder:
#   bash scripts/validate.sh          offline checks only (no cluster needed)
#   bash scripts/validate.sh --live   offline checks + read-only checks of the
#                                     live cluster (runs the read-only demos)
#
# Offline checks:
#   1. YAML style (yamllint) and shell scripts (bash -n, shellcheck)
#   2. App chart: helm lint --strict + kubeconform for every values file
#   3. Plain manifests, AppProjects, Applications: kubeconform -strict, with the
#      CRD schemas of ArgoCD from the datreeio CRDs-catalog
#   4. Third-party charts with this project's values (argo-cd, cloudnative-pg,
#      cluster, argocd-image-updater, vault, external-secrets): render +
#      kubeconform; the pinned chart versions match the Applications; the
#      vault/external-secrets pods meet Pod Security "restricted"
#   5. AppProject fences: every object an Application would deploy is allowed
#      by its AppProject (kind + namespace), as ArgoCD would check it
#   6. ArgoCD RBAC: the rendered policy passes "argocd admin settings rbac
#      validate" and every allowed/denied case of scripts/demo/argocd-rbac.sh
#   7. Pipeline: Jenkinsfile Groovy syntax, names that must match between the
#      Jenkinsfile, jenkins-casc.yaml, build-agent-pod.yaml and the Image
#      Updater config, ci/next-version.sh cases, and ci/gitops.sh against a
#      throw-away local Git repository (reads, ignoreTags + spec.info commits;
#      the edited files must pass kubeconform -strict)
#   8. Vault: policy files formatted (vault policy fmt); vault-init.sh,
#      vault-status.sh and vault-unseal.sh against a local throw-away Vault
#      server (the pinned CLI binary, 127.0.0.1 only) with a fake kubectl
# Needs network access to download schemas and the pinned charts (read only).
# Tools: scripts/install-tools.sh (kubectl, helm v4, argocd, kubeconform;
# vault; groovy-syntax with --groovy - skipped if missing); python3 with PyYAML;
# git; yamllint and shellcheck (those two are skipped if missing).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.local/bin:$PATH"   # the pinned tools first
cd "$ROOT"

K8S_VERSION=1.37.0
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
ARGOCD_CHART_VERSION=10.20.9      # same as scripts/install-argocd.sh
CNPG_OPERATOR_VERSION=0.30.0      # same as argocd/apps/cnpg-operator.yaml
CNPG_CLUSTER_VERSION=0.9.0        # same as argocd/apps/database.yaml
CNPG_REPO=https://cloudnative-pg.github.io/charts
IMAGE_UPDATER_CHART_VERSION=1.5.3 # same as argocd/apps/image-updater.yaml
VAULT_CHART_VERSION=0.35.0        # same as argocd/apps/vault.yaml
ESO_CHART_VERSION=2.15.0          # same as argocd/apps/external-secrets.yaml

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILED=0
RESULTS=()

section() { printf '\n== %s\n' "$*"; }
# result <exit-code> <description>
result() {
  if [[ "$1" -eq 0 ]]; then RESULTS+=("PASS  $2"); echo "PASS  $2"
  else RESULTS+=("FAIL  $2"); echo "FAIL  $2"; FAILED=1; fi
}
# try <description> <cmd...>: run a check, record PASS/FAIL, never stop the script
try() { local d="$1"; shift; if "$@"; then result 0 "$d"; else result 1 "$d"; fi; }
skip() { RESULTS+=("SKIP  $*"); echo "SKIP  $*"; }
kconform() { kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" "$@"; }

for tool in helm kubeconform argocd; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' not found - run scripts/install-tools.sh"; exit 1; }
done

# --- 1. Style ---------------------------------------------------------------------------
section "1. YAML and shell scripts"
if command -v yamllint >/dev/null; then
  try "yamllint (whole repo, .yamllint.yaml)" yamllint -s .
else
  skip "yamllint not installed"
fi
mapfile -t scripts < <(git ls-files --cached --others --exclude-standard '*.sh')
all_syntax_ok() { local f; for f in "${scripts[@]}"; do bash -n "$f" || return 1; done; }
try "bash -n (${#scripts[@]} scripts)" all_syntax_ok
if command -v shellcheck >/dev/null; then
  try "shellcheck (${#scripts[@]} scripts)" shellcheck "${scripts[@]}"
else
  skip "shellcheck not installed"
fi

# --- 2. App chart -----------------------------------------------------------------------
section "2. Helm chart charts/gitops-galaxy"
CHART=charts/gitops-galaxy
# Each entry: the values files given after values.yaml ("" = defaults only).
# app-dev uses values-dev.yaml + values-dev-images.yaml, like the Application.
for values in "" "values-dev.yaml values-dev-images.yaml" ci/image-version-values.yaml \
              ci/resources-values.yaml ci/env-values.yaml ../../scripts/demo/helm-demo-values.yaml; do
  args=(); name="defaults"
  for f in $values; do args+=(-f "$CHART/$f"); done
  [[ -n "$values" ]] && name="$values"
  try "helm lint --strict ($name)" helm lint --strict --quiet "$CHART" "${args[@]}"
  helm template gitops-galaxy "$CHART" -n app-dev "${args[@]}" > "$TMP/chart.yaml"
  try "kubeconform chart render ($name)" kconform "$TMP/chart.yaml"
done
helm template gitops-galaxy "$CHART" -n app-dev -f "$CHART/values-dev.yaml" \
  -f "$CHART/values-dev-images.yaml" --skip-tests > "$TMP/app-dev.yaml"
# The image tags must come from values-dev-images.yaml (the Image Updater's file) only.
images_from_one_file() {
  ! grep -q 'tag:' "$CHART/values-dev.yaml" \
    && [[ "$(grep -o 'tag: "[^"]*"' "$CHART/values-dev-images.yaml" | sort -u | wc -l)" -eq 1 ]]
}
try "app-dev image tags only in values-dev-images.yaml, one version for both images" images_from_one_file

# --- 3. Plain manifests and ArgoCD objects ---------------------------------------------
section "3. Manifests, AppProjects, Applications"
try "kubeconform manifests/ database/test-job.yaml argocd/ (with ArgoCD CRD schemas)" \
  kconform -schema-location default -schema-location "$CRD_SCHEMAS" \
    manifests database/test-job.yaml database/eso-vault-serviceaccount.yaml argocd/install/namespace.yaml \
    argocd/root-app.yaml argocd/projects argocd/apps

# --- 4. Third-party charts with our values ----------------------------------------------
section "4. Pinned third-party charts with this project's values"
helm template argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version "$ARGOCD_CHART_VERSION" -n argocd -f argocd/install/values.yaml > "$TMP/argocd.yaml"
try "kubeconform argo-cd $ARGOCD_CHART_VERSION (CRDs skipped)" \
  kconform -skip CustomResourceDefinition "$TMP/argocd.yaml"
helm template cnpg-operator cloudnative-pg --repo "$CNPG_REPO" --version "$CNPG_OPERATOR_VERSION" \
  -n database -f database/operator-values.yaml > "$TMP/cnpg-operator.yaml"
try "kubeconform cloudnative-pg $CNPG_OPERATOR_VERSION (CRDs skipped)" \
  kconform -skip CustomResourceDefinition "$TMP/cnpg-operator.yaml"
helm template galaxy-db cluster --repo "$CNPG_REPO" --version "$CNPG_CLUSTER_VERSION" \
  -n database -f database/cluster-values.yaml --skip-tests > "$TMP/cnpg-cluster.yaml"
{ echo "---"; cat database/test-job.yaml; echo "---"; cat database/eso-vault-serviceaccount.yaml; } >> "$TMP/cnpg-cluster.yaml"
try "kubeconform cluster $CNPG_CLUSTER_VERSION + test Job (CNPG schemas from the catalog)" \
  kconform -schema-location default -schema-location "$CRD_SCHEMAS" "$TMP/cnpg-cluster.yaml"
helm template argocd-image-updater argocd-image-updater --repo https://argoproj.github.io/argo-helm \
  --version "$IMAGE_UPDATER_CHART_VERSION" -n argocd -f argocd/image-updater/values.yaml > "$TMP/image-updater.yaml"
try "kubeconform argocd-image-updater $IMAGE_UPDATER_CHART_VERSION (CRD skipped)" \
  kconform -skip CustomResourceDefinition "$TMP/image-updater.yaml"
# The ImageUpdater object is checked against the schema of the CRD in the
# pinned chart itself (exactly the version that runs), converted to a JSON
# schema here. Unknown fields are rejected (strict), so a typo fails.
mkdir -p "$TMP/schemas"
python3 -c 'import yaml' 2>/dev/null || { echo "ERROR: python3 with PyYAML is needed"; exit 1; }
python3 - "$TMP/image-updater.yaml" "$TMP/schemas" <<'PY'
import json, sys, yaml
def strict(node):
    if isinstance(node, dict):
        if node.get("type") == "object" and "properties" in node:
            node.setdefault("additionalProperties", False)
        for v in node.values():
            strict(v)
    elif isinstance(node, list):
        for v in node:
            strict(v)
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d["kind"] == "CustomResourceDefinition":
        kind = d["spec"]["names"]["kind"].lower()
        for v in d["spec"]["versions"]:
            schema = v["schema"]["openAPIV3Schema"]
            schema["properties"].setdefault("apiVersion", {"type": "string"})
            schema["properties"].setdefault("kind", {"type": "string"})
            schema["properties"].setdefault("metadata", {"type": "object"})
            strict(schema)
            json.dump(schema, open(f"{sys.argv[2]}/{kind}_{v['name']}.json", "w"))
PY
try "kubeconform ImageUpdater app-dev (schema from the chart's CRD, strict)" \
  kconform -schema-location "$TMP/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    argocd/image-updater/app-dev.yaml
{ echo "---"; cat argocd/image-updater/app-dev.yaml; } >> "$TMP/image-updater.yaml"
# Vault + External Secrets Operator (Group 5). --skip-tests: ArgoCD never
# runs Helm test hooks (docs/build-log.md, Group 1), so they are not deployed.
helm template vault vault --repo https://helm.releases.hashicorp.com --version "$VAULT_CHART_VERSION" \
  -n vault -f vault/values.yaml --skip-tests > "$TMP/vault.yaml"
try "kubeconform vault $VAULT_CHART_VERSION" kconform "$TMP/vault.yaml"
helm template external-secrets external-secrets --repo https://charts.external-secrets.io \
  --version "$ESO_CHART_VERSION" -n external-secrets -f external-secrets/values.yaml > "$TMP/eso.yaml"
try "kubeconform external-secrets $ESO_CHART_VERSION (CRDs skipped)" \
  kconform -skip CustomResourceDefinition "$TMP/eso.yaml"
# pinned_in <file> <version>: the Application pins exactly the version checked here.
pinned_in() { grep -qE "^\s+targetRevision: $2\s*$" "$1"; }
pinned_all() {
  pinned_in argocd/apps/vault.yaml "$VAULT_CHART_VERSION" \
    && pinned_in argocd/apps/external-secrets.yaml "$ESO_CHART_VERSION" \
    && pinned_in argocd/apps/cnpg-operator.yaml "$CNPG_OPERATOR_VERSION" \
    && pinned_in argocd/apps/database.yaml "$CNPG_CLUSTER_VERSION" \
    && pinned_in argocd/apps/image-updater.yaml "$IMAGE_UPDATER_CHART_VERSION"
}
try "chart versions checked here = the versions pinned in argocd/apps/" pinned_all
# Only the namespaced stores exist (least privilege, external-secrets/values.yaml).
eso_no_cluster_kinds() {
  ! grep -qE '^\s+kind: (ClusterSecretStore|ClusterExternalSecret|ClusterGenerator|ClusterPushSecret|PushSecret)$' "$TMP/eso.yaml" \
    && grep -qE '^\s+kind: SecretStore$' "$TMP/eso.yaml" && grep -qE '^\s+kind: ExternalSecret$' "$TMP/eso.yaml"
}
try "external-secrets: SecretStore + ExternalSecret types only, no cluster-wide stores / PushSecret" eso_no_cluster_kinds
# restricted <file...>: every pod template meets the main rules of Pod
# Security "restricted" (the namespaces enforce it - a violation would only
# show live as pods that are never created).
restricted() {
  python3 - "$@" <<'PY'
import sys, yaml
errors = []
for f in sys.argv[1:]:
    for o in yaml.safe_load_all(open(f)):
        if not o or o["kind"] not in ("Deployment", "StatefulSet", "Job", "Pod"):
            continue
        spec = o["spec"] if o["kind"] == "Pod" else o["spec"]["template"]["spec"]
        name = f'{o["kind"]}/{o["metadata"]["name"]}'
        psc = spec.get("securityContext") or {}
        if spec.get("hostNetwork") or spec.get("hostPID") or spec.get("hostIPC"):
            errors.append(f"{name}: host namespaces")
        if any("hostPath" in v for v in spec.get("volumes") or []):
            errors.append(f"{name}: hostPath volume")
        for c in (spec.get("initContainers") or []) + spec["containers"]:
            csc = c.get("securityContext") or {}
            where = f'{name} container {c["name"]}'
            if csc.get("privileged"):
                errors.append(f"{where}: privileged")
            if csc.get("allowPrivilegeEscalation") is not False:
                errors.append(f"{where}: allowPrivilegeEscalation is not false")
            if "ALL" not in ((csc.get("capabilities") or {}).get("drop") or []):
                errors.append(f"{where}: capabilities.drop does not contain ALL")
            if set((csc.get("capabilities") or {}).get("add") or []) - {"NET_BIND_SERVICE"}:
                errors.append(f"{where}: adds capabilities")
            if not csc.get("runAsNonRoot", psc.get("runAsNonRoot")):
                errors.append(f"{where}: runAsNonRoot not set")
            if csc.get("runAsUser", psc.get("runAsUser")) == 0:
                errors.append(f"{where}: runs as UID 0")
            seccomp = (csc.get("seccompProfile") or psc.get("seccompProfile") or {}).get("type")
            if seccomp not in ("RuntimeDefault", "Localhost"):
                errors.append(f"{where}: seccompProfile is not RuntimeDefault")
for e in errors:
    print("   ", e)
sys.exit(1 if errors else 0)
PY
}
if python3 -c 'import yaml' 2>/dev/null; then
  try "Pod Security restricted: vault + external-secrets pods" restricted "$TMP/vault.yaml" "$TMP/eso.yaml"
fi

# --- 5. AppProject fences ---------------------------------------------------------------
section "5. AppProject fences (kinds and namespaces each Application deploys)"
# fence <project-file> <default-namespace|-> <manifest-file...>
#   project-file: a file with the AppProject (the first AppProject in it is used)
#   default namespace "-" = every namespaced object must set its own namespace
fence() {
  python3 - "$@" <<'PY'
import sys, yaml
project_file, default_ns, files = sys.argv[1], sys.argv[2], sys.argv[3:]
# The project file may hold several documents (argocd/root-app.yaml): use its AppProject.
spec = next(d for d in yaml.safe_load_all(open(project_file)) if d and d["kind"] == "AppProject")["spec"]
CLUSTER_KINDS = {"Namespace", "PersistentVolume", "StorageClass", "CustomResourceDefinition",
                 "ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration",
                 "ValidatingWebhookConfiguration"}
def allowed(lst, group, kind):
    return any(i["group"] in ("*", group) and i["kind"] in ("*", kind) for i in (lst or []))
namespaces = {d["namespace"] for d in spec.get("destinations", [])}
errors = []
for f in files:
    for o in yaml.safe_load_all(open(f)):
        if not o:
            continue
        kind, group = o["kind"], o["apiVersion"].rpartition("/")[0]
        name = f'{kind}/{o["metadata"]["name"]}'
        if kind in CLUSTER_KINDS:
            if not allowed(spec.get("clusterResourceWhitelist"), group, kind):
                errors.append(f"{name}: cluster-scoped kind not in clusterResourceWhitelist")
            continue
        if not allowed(spec.get("namespaceResourceWhitelist"), group, kind):
            errors.append(f"{name}: kind not in namespaceResourceWhitelist")
        ns = o["metadata"].get("namespace") or (None if default_ns == "-" else default_ns)
        if ns is None:
            errors.append(f"{name}: no metadata.namespace")
        elif ns not in namespaces:
            errors.append(f"{name}: namespace {ns} not in destinations")
for e in errors:
    print("   ", e)
sys.exit(1 if errors else 0)
PY
}
if python3 -c 'import yaml' 2>/dev/null; then
  try "gitops-galaxy <- app-dev chart render" fence argocd/projects/gitops-galaxy.yaml app-dev "$TMP/app-dev.yaml"
  try "platform <- cnpg-operator chart render" fence argocd/projects/platform.yaml database "$TMP/cnpg-operator.yaml"
  try "platform <- cluster chart render + test Job" fence argocd/projects/platform.yaml database "$TMP/cnpg-cluster.yaml"
  try "cluster-base <- manifests/{namespaces,storage,ingress} (all set a namespace)" \
    fence argocd/projects/cluster-base.yaml - manifests/namespaces/*.yaml manifests/storage/*.yaml manifests/ingress/*.yaml
  try "cicd <- manifests/cicd" fence argocd/projects/cicd.yaml cicd manifests/cicd/*.yaml
  try "image-updater <- argocd-image-updater chart render + ImageUpdater" \
    fence argocd/projects/image-updater.yaml argocd "$TMP/image-updater.yaml"
  try "secrets <- vault chart render" fence argocd/projects/secrets.yaml vault "$TMP/vault.yaml"
  try "secrets <- external-secrets chart render" fence argocd/projects/secrets.yaml external-secrets "$TMP/eso.yaml"
  try "bootstrap <- argocd/apps + argocd/projects" \
    fence argocd/root-app.yaml argocd argocd/apps/*.yaml argocd/projects/*.yaml
else
  skip "AppProject fences: python3 with PyYAML not available"
fi

# --- 6. ArgoCD RBAC ----------------------------------------------------------------------
section "6. ArgoCD RBAC policy (rendered argocd-rbac-cm)"
awk '/^# Source: argo-cd\/templates\/argocd-configs\/argocd-rbac-cm.yaml/ {f = 1} f && /^---/ {exit} f' \
  "$TMP/argocd.yaml" > "$TMP/rbac-cm.yaml"
try "argocd admin settings rbac validate" \
  argocd admin settings rbac validate --policy-file "$TMP/rbac-cm.yaml"
try "allowed/denied cases (scripts/demo/argocd-rbac.sh --policy-file)" \
  bash scripts/demo/argocd-rbac.sh --policy-file "$TMP/rbac-cm.yaml" >"$TMP/rbac.log" 2>&1
echo "      $(grep -c '^PASS' "$TMP/rbac.log" || true) cases passed"
grep '^FAIL' "$TMP/rbac.log" || true

# --- 7. Pipeline ---------------------------------------------------------------------------
section "7. Pipeline: Jenkinsfile and ci/ scripts"
if command -v groovy-syntax >/dev/null; then
  try "Jenkinsfile: Groovy syntax (groovy-syntax)" groovy-syntax Jenkinsfile
else
  skip "Jenkinsfile Groovy syntax: groovy-syntax not installed (scripts/install-tools.sh --groovy)"
fi

# Names that must match between files - a mismatch would only fail at run time.
pipeline_names() {
  python3 - <<'PY'
import re, yaml
jf = open("Jenkinsfile").read()
casc = yaml.safe_load(yaml.safe_load(open("manifests/cicd/jenkins-casc.yaml"))["data"]["casc.yaml"])
creds = {c[k]["id"] for d in casc["credentials"]["system"]["domainCredentials"] for c in d["credentials"] for k in c}
containers = {c["name"] for c in yaml.safe_load(open("ci/build-agent-pod.yaml"))["spec"]["containers"]}
iu = yaml.safe_load(open("argocd/image-updater/values.yaml"))["config"]
env = dict(re.findall(r"^\s+([A-Z_0-9]+)\s+= '([^']*)'", jf, re.M))
bots = env["BOT_AUTHORS"].split(",")
errors = []
for cid in sorted(set(re.findall(r"credentialsId: '([^']+)'", jf)) - creds):
    errors.append(f"credential '{cid}' is used in the Jenkinsfile but not defined in jenkins-casc.yaml")
for c in sorted(set(re.findall(r"container\('([^']+)'\)", jf)) - containers):
    errors.append(f"container '{c}' is used in the Jenkinsfile but missing in ci/build-agent-pod.yaml")
if env["BOT_NAME"] not in bots:
    errors.append("BOT_NAME is not in BOT_AUTHORS (the pipeline's own commits would start builds)")
if iu["git.user"] not in bots:
    errors.append(f"Image Updater git.user '{iu['git.user']}' is not in BOT_AUTHORS")
if "[skip ci]" not in iu["git.commit-message-template"].splitlines()[0]:
    errors.append("the Image Updater commit title has no [skip ci]")
for e in errors:
    print("   ", e)
raise SystemExit(1 if errors else 0)
PY
}
try "names match: credentials, containers, bot authors, [skip ci] in the Image Updater commit title" pipeline_names

# Loop guard: (1) the change log is read with the two approved getters (full
# message, the name in the commit) and never with the cut title (entry.msg) or
# the Jenkins user (entry.author); (2) the rule itself, cut out of the
# Jenkinsfile and run with Groovy, on commits like the ones that reach it.
loop_guard_static() {
  python3 - <<'PY'
import re, yaml
# code only - the comments explain entry.msg / entry.author on purpose
jf = "\n".join(l for l in open("Jenkinsfile").read().splitlines() if not l.strip().startswith("//"))
casc = yaml.safe_load(yaml.safe_load(open("manifests/cicd/jenkins-casc.yaml"))["data"]["casc.yaml"])
approved = set(casc["security"]["scriptApproval"]["approvedSignatures"])
errors = []
for getter, sig in (("authorName", "getAuthorName"), ("comment", "getComment")):
    if f"entry.{getter}" not in jf:
        errors.append(f"changeLog() does not read entry.{getter}")
    if f"method hudson.plugins.git.GitChangeSet {sig}" not in approved:
        errors.append(f"GitChangeSet {sig} is not approved in jenkins-casc.yaml")
for bad in re.findall(r"entry\.(msg|author\b(?!Name)|getMsg|getAuthor\(\))", jf):
    errors.append(f"the Jenkinsfile still reads entry.{bad} (cut title / Jenkins user)")
for e in errors:
    print("   ", e)
raise SystemExit(1 if errors else 0)
PY
}
try "loop guard reads the FULL message + the commit's own name (approved getters), not entry.msg/entry.author" loop_guard_static

loop_guard_rule() {
  local t="$TMP/loop-guard-test.groovy"
  sed -n '/^\/\/ --- loop guard rule: begin/,/^\/\/ --- loop guard rule: end/p' Jenkinsfile > "$t"
  grep -q "def loopGuardVerdict" "$t" || { echo "    rule markers not found in the Jenkinsfile"; return 1; }
  cat >> "$t" <<'GROOVY'
// --- test cases (validate.sh) ---
// The git plugin's title cut (GitChangeSet.splitString, TRUNCATE_LIMIT 72):
// shows why the full message is needed.
String cut72(String msg) {
    if (msg.length() <= 72 || !msg.contains(' ')) return msg
    int s = msg.lastIndexOf(' ', 72)
    return s == -1 ? msg.substring(0, msg.indexOf(' ')) : msg.substring(0, s)
}
List bots = 'argocd-image-updater,jenkins-gitops-galaxy'.tokenize(',')
String longTitle = 'ci may read its AppProjects + image-updater app; rollback = ignoreTags commit, wait for live ImageUpdater, then tags commit [skip ci]'
assert longTitle.length() > 72
assert !cut72(longTitle).contains('[skip ci]')     // the bug: the cut title lost it
def cases = [
    [author: 'someone',               message: longTitle + '\n',                         want: '[skip ci] in the title - no build'],
    [author: 'someone',               message: 'fix: short title\n\nbody line\n[skip ci]\n', want: '[skip ci] in the message body - no build'],
    [author: 'someone',               message: 'demo [skip ci]\n',                         want: '[skip ci] in the title - no build'],
    [author: 'jenkins-gitops-galaxy', message: 'ci(jenkins): something long enough to be cut at seventy-two characters\n', want: 'bot author - no build'],
    [author: 'argocd-image-updater',  message: 'chore(image-updater): app-dev images\n',  want: 'bot author - no build'],
    [author: 'someone',               message: 'feat: change the page title\n',          want: 'needs a build'],
    [author: 'jenkins',               message: 'feat: a user named like the e-mail part\n', want: 'needs a build'],
    [author: '',                      message: '',                                         want: 'needs a build'],
]
int bad = 0
for (c in cases) {
    String got = loopGuardVerdict(c.author, c.message, bots)
    if (got != c.want) { println "    ${c.author}: '${firstLine(c.message)}' -> '${got}' (expected '${c.want}')"; bad++ }
}
assert firstLine(longTitle + '\nbody') == longTitle
// Empty change log of a polling build: first build vs a poll that overlapped
// with the start of the previous build (it already built the commits).
assert emptyChangeLogReason(null).contains('first build of this job')
assert emptyChangeLogReason(15).startsWith('no new commits since build #15 - it already built them')
assert !emptyChangeLogReason(15).contains('first')
if (bad) { System.exit(1) }
println "    ${cases.size()} cases OK"
GROOVY
  groovy-run "$t"
}
if command -v groovy-run >/dev/null; then
  try "loop guard rule (Groovy, from the Jenkinsfile): [skip ci] in a >72-char title or the body, bot authors, empty change log reason" loop_guard_rule
else
  skip "loop guard rule: groovy-run not installed (scripts/install-tools.sh --groovy)"
fi

next_version_cases() {
  printf '%s\n' 1.0.0 1.0.7 1.1.0 latest ci-build-3 ci-build-3-broken 2.0.0 > "$TMP/tags.txt"
  printf '%s\n' 1.0.9 > "$TMP/ignored.txt"
  [[ "$(bash ci/next-version.sh 1.0 "$TMP/tags.txt" "$TMP/ignored.txt" 2>/dev/null)" == "1.0.10" ]] \
    && [[ "$(bash ci/next-version.sh 1.0 "$TMP/tags.txt" 2>/dev/null)" == "1.0.8" ]] \
    && [[ "$(bash ci/next-version.sh 3.1 "$TMP/tags.txt" 2>/dev/null)" == "3.1.0" ]]
}
try "ci/next-version.sh: skips Docker Hub tags + ignoreTags, ignores non-X.Y.Z tags" next_version_cases

# ci/rollback-target.sh: the rules come from a copy of the real ImageUpdater
# file, changed per case (ignoreTags / constraint / allowTags).
rollback_target_cases() {
  local iu="$TMP/rt-iu.yaml" b="$TMP/rt-backend.txt" f="$TMP/rt-frontend.txt" got
  # rt_iu <ignoreTags as JSON> [constraint] [allowTags]
  rt_iu() {
    python3 - "$iu" "$@" <<'PY'
import json, sys, yaml
out, ignore = sys.argv[1], json.loads(sys.argv[2])
d = yaml.safe_load(open("argocd/image-updater/app-dev.yaml"))
ref = d["spec"]["applicationRefs"][0]
ref["commonUpdateSettings"]["ignoreTags"] = ignore
if len(sys.argv) > 3:
    for img in ref["images"]:
        img["imageName"] = img["imageName"].rsplit(":", 1)[0] + ":" + sys.argv[3]
if len(sys.argv) > 4:
    ref["commonUpdateSettings"]["allowTags"] = sys.argv[4]
yaml.safe_dump(d, open(out, "w"))
PY
  }
  # expect <want> <case>: run with the current files, compare.
  expect() {
    got="$(bash ci/rollback-target.sh "$iu" "$b" "$f" 2>/dev/null || true)"
    [[ "$got" == "$1" ]] || { echo "    $2: expected '$1', got '$got'"; return 1; }
  }
  printf '%s\n' 1.0.8 1.0.9 1.0.10 > "$b"; cp "$b" "$f"
  rt_iu '[]';                 expect 1.0.10 "numeric sort (1.0.10 > 1.0.9)" || return 1
  rt_iu '["1.0.10"]';         expect 1.0.9  "ignored version skipped" || return 1
  printf '%s\n' 1.0.1 1.0.9 1.0.10 1.0.11 > "$b"; cp "$b" "$f"
  rt_iu '["1.0.1*"]';         expect 1.0.9  "ignoreTags glob pattern" || return 1
  printf '%s\n' 1.0.2 1.1.0 2.0.0 latest ci-build-7 ci-build-7-broken 1.0.3-rc1 v1.0.5 1.0 > "$b"; cp "$b" "$f"
  rt_iu '[]';                 expect 1.0.2  "outside ~1.0 and non-X.Y.Z tags skipped" || return 1
  printf '%s\n' 1.0.3 1.0.4 > "$b"; printf '%s\n' 1.0.3 > "$f"
  rt_iu '[]';                 expect 1.0.3  "version must exist for BOTH images" || return 1
  printf '%s\n' 1.0.5 2.3.0 2.3.4 2.4.0 > "$b"; cp "$b" "$f"
  rt_iu '[]' '~2.3';          expect 2.3.4  "constraint read from the file (~2.3)" || return 1
  printf '%s\n' 1.0.4 1.0.7 > "$b"; cp "$b" "$f"
  rt_iu '[]' '~1.0' 'regexp:^1\.0\.[0-5]$'; expect 1.0.4 "allowTags read from the file" || return 1
  rt_iu '["1.0.4", "1.0.7"]'
  if bash ci/rollback-target.sh "$iu" "$b" "$f" >/dev/null 2>"$TMP/rt-err.txt"; then
    echo "    no candidate: should fail"; return 1
  fi
  grep -q "no version to roll back to" "$TMP/rt-err.txt" || { echo "    no candidate: unclear error: $(cat "$TMP/rt-err.txt")"; return 1; }
}
try "ci/rollback-target.sh: numeric sort, ignoreTags (globs), ~constraint + allowTags from the file, both images, no candidate = error" \
  rollback_target_cases

# ci/gitops.sh against a local copy of the three files it reads/writes (from
# this working tree), served as a bare repository - no network, no Gitea.
# Runs in a subshell ( ... ): its exported test variables stay inside.
gitops_cases() (
  local work="$TMP/gitops-work" bare="$TMP/gitops-bare.git" f out
  rm -rf "$work" "$bare" "$TMP/gitops-clone"
  for f in argocd/apps/app-dev.yaml argocd/image-updater/app-dev.yaml charts/gitops-galaxy/values-dev-images.yaml; do
    mkdir -p "$work/$(dirname "$f")"; cp "$f" "$work/$f"
  done
  # Start from an empty ignoreTags list (the live one may already list versions).
  python3 - "$work/argocd/image-updater/app-dev.yaml" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
s, n = re.subn(r"(\n([ ]*)ignoreTags:)[ ]*(?:\[\])?\n(?:\2  - .*\n)*", r"\1 []\n", s)
assert n == 1, "ignoreTags not found"
open(p, "w").write(s)
PY
  git -C "$work" init --quiet -b main
  git -C "$work" -c user.name=test -c user.email=test@test add .
  git -C "$work" -c user.name=test -c user.email=test@test commit --quiet -m "start"
  git clone --quiet --bare "$work" "$bare"
  export REPO_URL="file://$bare" GIT_USERNAME=unused GIT_PASSWORD=unused \
         BOT_NAME=jenkins-gitops-galaxy BOT_EMAIL=jenkins@gitops-galaxy.local GITOPS_DIR="$TMP/gitops-clone"
  local tags
  tags="$(grep -o 'tag: "[^"]*"' charts/gitops-galaxy/values-dev-images.yaml | cut -d'"' -f2 | xargs)"
  [[ "$(bash ci/gitops.sh line)" == "1.0" ]] || { echo "    line"; return 1; }
  [[ "$(bash ci/gitops.sh images)" == "$tags" ]] || { echo "    images"; return 1; }
  [[ -z "$(bash ci/gitops.sh ignored)" ]] || { echo "    ignored (expected empty)"; return 1; }
  bash ci/gitops.sh record --build "#1 version 9.9.1" --result "FAILED: 9.9.1 - rolling back" \
    --message "ci(jenkins): test ignore" --ignore 9.9.1 >/dev/null 2>&1 || { echo "    record 1"; return 1; }
  bash ci/gitops.sh record --build "#2 version 9.9.2" --result "FAILED: 9.9.2 - rolled back to ${tags%% *}" \
    --message "ci(jenkins): test ignore 2" --ignore 9.9.2 >/dev/null 2>&1 || { echo "    record 2"; return 1; }
  out="$(bash ci/gitops.sh record --build "#2 version 9.9.2" --result "FAILED: 9.9.2 - rolled back to ${tags%% *}" \
    --message "again" --ignore 9.9.2 2>&1)"
  grep -q "nothing changed" <<<"$out" || { echo "    record 3 should change nothing"; return 1; }
  [[ "$(bash ci/gitops.sh ignored | xargs)" == "9.9.2 9.9.1" ]] || { echo "    ignoreTags after record"; return 1; }
  [[ "$(git -C "$bare" log -1 --format='%an|%s' main)" == "jenkins-gitops-galaxy|ci(jenkins): test ignore 2 [skip ci]" ]] \
    || { echo "    commit author/title: $(git -C "$bare" log -1 --format='%an|%s' main)"; return 1; }
  [[ "$(bash ci/gitops.sh wait-images "${tags%% *}" 5 2>/dev/null | cut -d' ' -f1)" == "${tags%% *}" ]] || { echo "    wait-images"; return 1; }
  ! bash ci/gitops.sh wait-images "!${tags%% *}" 0 >/dev/null 2>&1 || { echo "    wait-images ! should time out"; return 1; }
  # Rollback of 1.0.5 = TWO commits. Tags first is refused (wrong order).
  printf '%s\n' 1.0.0 1.0.3 1.0.4 1.0.5 latest > "$TMP/rb-backend.txt"
  printf '%s\n' 1.0.0 1.0.3 1.0.4 1.0.5 > "$TMP/rb-frontend.txt"
  rb_tags() {
    bash ci/gitops.sh rollback --failed 1.0.5 --build "#3 version 1.0.5" --result "FAILED: 1.0.5 - rolling back" \
      --message "${1:-ci(jenkins): roll back app-dev 2/2 - image tags back (1.0.5 failed)}" \
      "$TMP/rb-backend.txt" "$TMP/rb-frontend.txt"
  }
  if rb_tags >/dev/null 2>"$TMP/rb-err.txt"; then echo "    rollback before the ignore commit must fail"; return 1; fi
  grep -q "not in ignoreTags on main" "$TMP/rb-err.txt" || { echo "    rollback order error unclear"; return 1; }
  # 1/2: ignoreTags only.
  out="$(bash ci/gitops.sh record --ignore 1.0.5 --build "#3 version 1.0.5" --result "FAILED: 1.0.5 - rolling back" \
    --message "ci(jenkins): roll back app-dev 1/2 - ignore 1.0.5 (deploy failed)" 2>/dev/null)" || { echo "    rollback 1/2"; return 1; }
  [[ "$out" == "$(git -C "$bare" rev-parse main)" ]] || { echo "    rollback 1/2: printed commit"; return 1; }
  [[ "$(git -C "$bare" show --name-only --format= main | sort | xargs)" == \
     "argocd/apps/app-dev.yaml argocd/image-updater/app-dev.yaml" ]] || { echo "    rollback 1/2: must not touch the tags"; return 1; }
  [[ "$(bash ci/gitops.sh images)" == "$tags" ]] || { echo "    rollback 1/2: tags changed"; return 1; }
  # 2/2: the tags = 1.0.4 (highest allowed, not ignored, in BOTH images).
  out="$(rb_tags 2>/dev/null)" || { echo "    rollback 2/2"; return 1; }
  [[ "$out" == "1.0.4|$(git -C "$bare" rev-parse --short=7 main)|new|jenkins-gitops-galaxy" ]] \
    || { echo "    rollback 2/2 output: '$out'"; return 1; }
  [[ "$(bash ci/gitops.sh images)" == "1.0.4 1.0.4" ]] || { echo "    rollback 2/2: image tags"; return 1; }
  [[ "$(bash ci/gitops.sh ignored | xargs)" == "1.0.5 9.9.2 9.9.1" ]] || { echo "    rollback: ignoreTags"; return 1; }
  # 2/2 changes only the tags (spec.info already says "rolling back" since 1/2).
  [[ "$(git -C "$bare" show --name-only --format= main | xargs)" == \
     "charts/gitops-galaxy/values-dev-images.yaml" ]] || { echo "    rollback 2/2: files"; return 1; }
  [[ "$(git -C "$bare" log -2 --format='%an|%s' main | xargs -d '\n')" == \
     "jenkins-gitops-galaxy|ci(jenkins): roll back app-dev 2/2 - image tags back (1.0.5 failed) [skip ci] jenkins-gitops-galaxy|ci(jenkins): roll back app-dev 1/2 - ignore 1.0.5 (deploy failed) [skip ci]" ]] \
    || { echo "    rollback commits author/title: $(git -C "$bare" log -2 --format='%an|%s' main)"; return 1; }
  git -C "$bare" show main:charts/gitops-galaxy/values-dev-images.yaml > "$TMP/images-edited.yaml"
  [[ "$(head -1 "$TMP/images-edited.yaml")" == "# values-dev-images.yaml"* ]] || { echo "    rollback: header comment lost"; return 1; }
  # The same again (the 60 s re-check found nothing to do): no commit, same answer.
  out="$(rb_tags again 2>"$TMP/rb-err.txt")" || { echo "    rollback again"; return 1; }
  grep -q "nothing changed" "$TMP/rb-err.txt" || { echo "    rollback again should change nothing"; return 1; }
  [[ "$out" == "1.0.4|$(git -C "$bare" rev-parse --short=7 main)|none|jenkins-gitops-galaxy" ]] \
    || { echo "    rollback again output: '$out'"; return 1; }
  # Text-sort edge case: 1.0.4 fails; after 1/2 the Image Updater itself
  # writes the target 1.0.3 first. 2/2 then has nothing to do and must say
  # who set the tags (no misleading "2/2 main commit ...").
  bash ci/gitops.sh record --ignore 1.0.4 --build "#4 version 1.0.4" --result "FAILED: 1.0.4 - rolling back" \
    --message "ci(jenkins): roll back app-dev 1/2 - ignore 1.0.4 (deploy failed)" >/dev/null 2>&1 || { echo "    edge 1/2"; return 1; }
  git clone --quiet "$bare" "$TMP/updater-clone"
  sed -i 's/tag: "1.0.4"/tag: "1.0.3"/' "$TMP/updater-clone/charts/gitops-galaxy/values-dev-images.yaml"
  git -C "$TMP/updater-clone" -c user.name=argocd-image-updater -c user.email=argocd-image-updater@gitops-galaxy.local \
    commit --quiet -am "chore(image-updater): app-dev images [skip ci]"
  git -C "$TMP/updater-clone" push --quiet origin HEAD:main
  out="$(bash ci/gitops.sh rollback --failed 1.0.4 --build "#4 version 1.0.4" --result "FAILED: 1.0.4 - rolling back" \
    --message "ci(jenkins): roll back app-dev 2/2 - image tags back (1.0.4 failed)" \
    "$TMP/rb-backend.txt" "$TMP/rb-frontend.txt" 2>"$TMP/rb-err.txt")" || { echo "    edge 2/2"; return 1; }
  [[ "$out" == "1.0.3|$(git -C "$bare" rev-parse --short=7 main)|none|argocd-image-updater" ]] \
    || { echo "    edge 2/2 output: '$out'"; return 1; }
  grep -q "2/2: no commit needed - main already has 1.0.3 (commit $(git -C "$bare" rev-parse --short=7 main) by argocd-image-updater)" \
    "$TMP/rb-err.txt" || { echo "    edge 2/2 log line missing: $(cat "$TMP/rb-err.txt")"; return 1; }
  [[ "$(git -C "$bare" log -1 --format=%an main)" == "argocd-image-updater" ]] || { echo "    edge: 2/2 must not commit"; return 1; }
  # The edited files must still be valid objects (strict schemas).
  git -C "$bare" show main:argocd/image-updater/app-dev.yaml > "$TMP/iu-edited.yaml"
  git -C "$bare" show main:argocd/apps/app-dev.yaml > "$TMP/app-edited.yaml"
  kconform -schema-location "$TMP/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$TMP/iu-edited.yaml" >/dev/null \
    || { echo "    edited ImageUpdater fails kubeconform"; return 1; }
  kconform -schema-location default -schema-location "$CRD_SCHEMAS" "$TMP/app-edited.yaml" >/dev/null \
    || { echo "    edited Application fails kubeconform"; return 1; }
  if command -v yamllint >/dev/null; then
    yamllint -s -c .yamllint.yaml "$TMP/iu-edited.yaml" "$TMP/app-edited.yaml" "$TMP/images-edited.yaml" \
      || { echo "    edited files fail yamllint"; return 1; }
  fi
)
try "ci/gitops.sh: reads, ignoreTags + spec.info commits, rollback = 2 commits (ignoreTags, then tags; wrong order refused; updater-first edge case = no 2/2 commit), [skip ci], bot author, edited files valid" \
  gitops_cases

# --- Live (optional) ---------------------------------------------------------------------
if [[ "${1:-}" == "--live" ]]; then
  section "Live, read-only (kubectl/argocd connected to the cluster)"
  for demo in argocd-status.sh argocd-rbac.sh db-status.sh image-updater-status.sh jenkins-status.sh; do
    try "scripts/demo/$demo" bash "scripts/demo/$demo"
  done
fi

# --- 8. Vault policies and scripts ------------------------------------------------------
section "8. Vault: policies and scripts (local throw-away Vault, no cluster)"
# policies_formatted: every policy file is exactly as "vault policy fmt" writes it.
policies_formatted() {
  local f
  for f in vault/policies/*.hcl; do
    cp "$f" "$TMP/fmt.hcl"
    if ! vault policy fmt "$TMP/fmt.hcl" >/dev/null || ! cmp -s "$f" "$TMP/fmt.hcl"; then
      echo "    $f is not formatted (vault policy fmt)"; return 1
    fi
  done
}
# vault_scripts_e2e: run vault-init.sh, vault-status.sh and vault-unseal.sh
# against a real Vault server (the pinned CLI binary in server mode, Raft
# storage in $TMP, 127.0.0.1 only) and a fake kubectl that answers like the
# cluster. Proves: init + unseal + kv-v2 + auth + policies + roles + import
# of existing passwords; a second run changes nothing; the demo passes
# (except the real Kubernetes login, which needs the cluster); no secret
# value is ever printed; sealed -> FAIL with the hint, vault-unseal.sh fixes
# it; the two init-file guards stop with a clear error.
vault_scripts_e2e() {
  local d="$TMP/vault-e2e" port=18299 pid out rc=0
  mkdir -p "$d/raft" "$d/bin"
  cat > "$d/vault.hcl" <<EOF
storage "raft" {
  path    = "$d/raft"
  node_id = "vault-0"
}
listener "tcp" {
  address     = "127.0.0.1:$port"
  tls_disable = 1
}
api_addr      = "http://127.0.0.1:$port"
cluster_addr  = "http://127.0.0.1:$((port - 1))"
disable_mlock = true
EOF
  cat > "$d/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# fake kubectl (validate.sh): answers like the cluster for the Vault scripts
case "$*" in
  "get pod vault-0 -n vault") exit 0 ;;
  port-forward*) exec sleep 600 ;;              # Vault already listens on the port
  wait\ pod*) exit 0 ;;
  "get secret galaxy-db-app -n database -o jsonpath={.data.password}") printf 'dev-secret-123' | base64 ;;
  "get secret galaxy-db-app-staging -n database -o jsonpath={.data.password}") printf 'staging-secret-456' | base64 ;;
  "get secret galaxy-db-app-prod -n database"*) exit 1 ;;   # missing -> random password
  "get application vault -n argocd"*) printf 'Synced/Healthy' ;;
  "get pods,pvc -n vault") echo "pod/vault-0 Running" ;;
  "get pvc data-vault-0 -n vault"*) printf 'Bound 1Gi' ;;
  "get serviceaccount eso-vault -n database") exit 1 ;;
  *) echo "fake kubectl: unexpected: $*" >&2; exit 99 ;;
esac
EOF
  chmod +x "$d/bin/kubectl"
  start_server() {
    vault server -config="$d/vault.hcl" > "$d/server.log" 2>&1 &
    pid=$!
    local i
    for ((i = 0; i < 40; i++)); do
      curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/v1/sys/health" && return 0
      sleep 0.25
    done
    echo "    local Vault did not start (port $port busy?)"; return 1
  }
  # Everything below runs in a subshell with the test environment; the server
  # is stopped whatever happens.
  start_server || return 1
  (
    set +e
    # shellcheck disable=SC2030  # the fake kubectl is meant for this subshell only
    export PATH="$d/bin:$PATH" VAULT_LOCAL_PORT=$port VAULT_INIT_FILE="$d/vault-init.json" VAULT_TEST_OUTSIDE_CLUSTER=1
    unset VAULT_TOKEN
    fail() { echo "    $*"; exit 1; }
    bash scripts/vault-init.sh > "$d/init1.log" 2>&1 || { tail -5 "$d/init1.log"; fail "vault-init.sh (first run) failed"; }
    [[ "$(stat -c %a "$d/vault-init.json")" == "600" ]] || fail "vault-init.json is not mode 600"
    bash scripts/vault-init.sh > "$d/init2.log" 2>&1 || fail "vault-init.sh (second run) failed"
    [[ "$(grep -c 'kept' "$d/init2.log")" -ge 6 ]] || fail "second run changed something (expected 'kept' everywhere)"
    export VAULT_ADDR="http://127.0.0.1:$port"
    VAULT_TOKEN="$(jq -r .root_token "$d/vault-init.json")"; export VAULT_TOKEN
    [[ "$(vault kv get -field=password -mount=secret gitops-galaxy/dev/database)" == "dev-secret-123" ]] \
      || fail "dev password not imported exactly (no newline, same value)"
    [[ "$(vault kv get -field=password -mount=secret gitops-galaxy/prod/database | wc -c)" -eq 48 ]] \
      || fail "prod password not generated (48 hex characters)"
    unset VAULT_TOKEN VAULT_ADDR
    bash scripts/demo/vault-status.sh > "$d/status.log" 2>&1
    fails="$(grep -c '^FAIL' "$d/status.log")"
    [[ "$fails" -eq 1 ]] && grep -q '^FAIL  ServiceAccount database/eso-vault exists' "$d/status.log" \
      || { grep '^FAIL' "$d/status.log"; fail "vault-status.sh: expected only the cluster-only login check to fail"; }
    [[ "$(grep -c '^PASS' "$d/status.log")" -ge 29 ]] || fail "vault-status.sh: too few PASS lines"
    grep -qE 'dev-secret-123|staging-secret-456|"root_token"|hvs\.' "$d"/*.log \
      && fail "a secret value or token was printed"
    VAULT_ADDR="http://127.0.0.1:$port" VAULT_TOKEN="$(jq -r .root_token "$d/vault-init.json")" vault operator seal >/dev/null
    grep -q 'Vault is sealed: run  bash scripts/vault-unseal.sh' <<<"$(bash scripts/demo/vault-status.sh 2>&1)" \
      || fail "vault-status.sh does not report a sealed Vault"
    bash scripts/vault-unseal.sh > "$d/unseal.log" 2>&1 && grep -q 'sealed=false' "$d/unseal.log" \
      || fail "vault-unseal.sh did not unseal"
    grep -q 'already unsealed' <<<"$(bash scripts/vault-unseal.sh 2>&1)" || fail "vault-unseal.sh second run"
    mv "$d/vault-init.json" "$d/hold.json"
    grep -q 'is missing' <<<"$(bash scripts/vault-init.sh 2>&1)" || fail "guard: initialized Vault without the init file"
    mv "$d/hold.json" "$d/vault-init.json"
    exit 0
  ) || rc=1
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  # Guard 2: a NEW (empty) Vault and an old init file -> refuse.
  if [[ "$rc" -eq 0 ]]; then
    rm -rf "$d/raft"; mkdir -p "$d/raft"
    start_server || return 1
    # shellcheck disable=SC2031  # PATH here is the script's own, unchanged
    out="$(PATH="$d/bin:$PATH" VAULT_LOCAL_PORT=$port VAULT_INIT_FILE="$d/vault-init.json" bash scripts/vault-init.sh 2>&1 || true)"
    grep -q 'belongs to an older Vault' <<<"$out" || { echo "    guard: old init file + new Vault"; rc=1; }
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  fi
  return "$rc"
}
if command -v vault >/dev/null; then
  try "vault/policies/*.hcl formatted (vault policy fmt)" policies_formatted
  try "vault-init.sh / vault-status.sh / vault-unseal.sh against a local Vault (init, re-run, import, no values printed, sealed + unseal, guards)" vault_scripts_e2e
else
  skip "Vault checks: vault CLI not installed (bash scripts/install-tools.sh)"
fi

section "Summary"
printf '  %s\n' "${RESULTS[@]}"
if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; exit 1; fi
