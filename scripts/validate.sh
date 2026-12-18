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
#      CRD schemas of ArgoCD from the datreeio CRDs-catalog (database/vault-secrets.yaml:
#      in section 4, with the schemas of the pinned ESO chart's CRDs)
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
#   9. Database secrets (Group 5): the Cluster render, database/vault-secrets.yaml,
#      vault-init.sh and the Vault policy agree (roles, Secrets, store, sync
#      waves); pg_hba first-match simulation with the operator's own template
#      (downloaded at the deployed operator version); self-tests that both
#      checks fail on known-bad changes
#  10. Environments (Group 5): app-dev/staging/prod Applications match app-dev's
#      settings; each environment's ESO objects use ITS Vault role, ServiceAccount
#      and path only (checked against vault-init.sh and vault/policies/); the
#      worst case fits each namespace quota; the Image Updater watches only
#      app-dev; self-tests with known-bad changes
#  11. Promotion (Group 5, step 5e): ci/gitops.sh promote/restore against a
#      throw-away Git repository, the promotion gate of ci/argocd.sh with a
#      fake argocd, the Jenkinsfile loop guard and names, the demos with
#      failing tools; self-tests with known-bad copies
#  12. Password rotation (Group 5, step 5f): scripts/demo/secret-rotation.sh
#      against a local throw-away Vault and a fake cluster (prod refused
#      without --yes, the whole chain, old password refused, nothing leaked,
#      stdin only); self-test with a copy that leaks the password
#  13. Documentation (Group 6): every repository path and script name in
#      README.md and docs/review-runbook.md exists in a clone (a gitignored
#      path counts as missing); self-test with a copy that names a missing
#      script, a missing values file and a gitignored file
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
# app-<env> uses values-<env>.yaml + values-<env>-images.yaml, like the Application.
# The ESO kinds (SecretStore, ExternalSecret) are skipped here; section 4
# checks them strictly against the CRDs of the pinned ESO chart.
for values in "" "values-dev.yaml values-dev-images.yaml" "values-staging.yaml values-staging-images.yaml" \
              "values-prod.yaml values-prod-images.yaml" ci/image-version-values.yaml \
              ci/resources-values.yaml ci/env-values.yaml ../../scripts/demo/helm-demo-values.yaml; do
  args=(); name="defaults"
  for f in $values; do args+=(-f "$CHART/$f"); done
  [[ -n "$values" ]] && name="$values"
  try "helm lint --strict ($name)" helm lint --strict --quiet "$CHART" "${args[@]}"
  helm template gitops-galaxy "$CHART" -n app-dev "${args[@]}" > "$TMP/chart.yaml"
  try "kubeconform chart render ($name)" kconform -skip SecretStore,ExternalSecret "$TMP/chart.yaml"
done
# The renders exactly as the three Applications deploy them (namespace, values files).
for env in dev staging prod; do
  helm template gitops-galaxy "$CHART" -n "app-$env" -f "$CHART/values-$env.yaml" \
    -f "$CHART/values-$env-images.yaml" --skip-tests > "$TMP/app-$env.yaml"
done
# The defaults (and so the helm-demo release) must not contain the ESO
# objects: helm-demo has no Vault role.
no_eso_by_default() {
  helm template gitops-galaxy "$CHART" -n helm-demo -f scripts/demo/helm-demo-values.yaml > "$TMP/helm-demo.yaml"
  ! grep -qE '^kind: (SecretStore|ExternalSecret|ServiceAccount)$' "$TMP/helm-demo.yaml"
}
try "helm-demo render (and the defaults) contain no Vault/ESO objects" no_eso_by_default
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
# crd_schemas <render> <dir>: every CRD in the render -> <dir>/<kind>_<version>.json
crd_schemas() {
  python3 - "$1" "$2" <<'PY'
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
}
crd_schemas "$TMP/image-updater.yaml" "$TMP/schemas"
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
# The SecretStore/ExternalSecrets of the database (step 5c) against the CRDs
# of the pinned ESO chart itself (strict: a misspelt field fails).
mkdir -p "$TMP/eso-schemas"
crd_schemas "$TMP/eso.yaml" "$TMP/eso-schemas"
try "kubeconform database/vault-secrets.yaml (SecretStore + ExternalSecrets, schemas from the ESO $ESO_CHART_VERSION CRDs, strict)" \
  kconform -schema-location "$TMP/eso-schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" database/vault-secrets.yaml
try "kubeconform app-dev/staging/prod renders incl. SecretStore + ExternalSecret (ESO CRD schemas, strict)" \
  kconform -schema-location default -schema-location "$TMP/eso-schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "$TMP/app-dev.yaml" "$TMP/app-staging.yaml" "$TMP/app-prod.yaml"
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
  try "Pod Security restricted: app-dev/staging/prod pods (incl. the Secret volume + fsGroup)" \
    restricted "$TMP/app-dev.yaml" "$TMP/app-staging.yaml" "$TMP/app-prod.yaml"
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
  for env in dev staging prod; do
    try "gitops-galaxy <- app-$env chart render (incl. ServiceAccount, SecretStore, ExternalSecret)" \
      fence argocd/projects/gitops-galaxy.yaml "app-$env" "$TMP/app-$env.yaml"
  done
  try "platform <- cnpg-operator chart render" fence argocd/projects/platform.yaml database "$TMP/cnpg-operator.yaml"
  try "platform <- cluster chart render + test Job + SA + vault-secrets.yaml" \
    fence argocd/projects/platform.yaml database "$TMP/cnpg-cluster.yaml" database/vault-secrets.yaml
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
  for demo in argocd-status.sh argocd-rbac.sh db-status.sh db-secrets.sh envs-status.sh image-updater-status.sh jenkins-status.sh; do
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
# of existing passwords (the ESO Secret before the old names); the ESO
# refresh after init and unseal; a second run changes nothing; the demo passes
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
  # Import order of vault-init.sh step 7: the ESO Secret first, then the old names.
  "get secret galaxy-db-role-app-dev -n database"*) exit 1 ;;                # dev: only the old operator Secret
  "get secret galaxy-db-app -n database -o jsonpath={.data.password}") printf 'dev-secret-123' | base64 ;;
  "get secret galaxy-db-role-app-staging -n database -o jsonpath={.data.password}") printf 'staging-secret-456' | base64 ;;
  "get secret galaxy-db-app-staging -n database -o jsonpath={.data.password}") printf 'legacy-wrong-789' | base64 ;;
  "get secret galaxy-db-role-app-prod -n database"*) exit 1 ;;               # prod: nothing -> random password
  "get secret galaxy-db-app-prod -n database"*) exit 1 ;;
  # eso_refresh (vault-lib.sh): one namespace with a SecretStore
  "get secretstores -A -o jsonpath="*) echo database ;;
  "annotate secretstores --all -n database force-sync="*" --overwrite") exit 0 ;;
  "wait secretstores --all -n database --for=condition=Ready --timeout=30s") exit 0 ;;
  "annotate externalsecrets --all -n database force-sync="*" --overwrite") exit 0 ;;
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
    [[ "$(vault kv get -field=password -mount=secret gitops-galaxy/staging/database)" == "staging-secret-456" ]] \
      || fail "staging: the ESO Secret galaxy-db-role-app-staging must win over the old galaxy-db-app-staging"
    grep -q 'database: ExternalSecrets asked to sync now' "$d/init1.log" || fail "vault-init.sh did not refresh ESO"
    [[ "$(vault kv get -field=password -mount=secret gitops-galaxy/prod/database | wc -c)" -eq 48 ]] \
      || fail "prod password not generated (48 hex characters)"
    unset VAULT_TOKEN VAULT_ADDR
    bash scripts/demo/vault-status.sh > "$d/status.log" 2>&1
    fails="$(grep -c '^FAIL' "$d/status.log")"
    [[ "$fails" -eq 1 ]] && grep -q '^FAIL  ServiceAccount database/eso-vault exists' "$d/status.log" \
      || { grep '^FAIL' "$d/status.log"; fail "vault-status.sh: expected only the cluster-only login check to fail"; }
    [[ "$(grep -c '^PASS' "$d/status.log")" -ge 29 ]] || fail "vault-status.sh: too few PASS lines"
    grep -qE 'dev-secret-123|staging-secret-456|legacy-wrong-789|"root_token"|hvs\.' "$d"/*.log \
      && fail "a secret value or token was printed"
    VAULT_ADDR="http://127.0.0.1:$port" VAULT_TOKEN="$(jq -r .root_token "$d/vault-init.json")" vault operator seal >/dev/null
    grep -q 'Vault is sealed: run  bash scripts/vault-unseal.sh' <<<"$(bash scripts/demo/vault-status.sh 2>&1)" \
      || fail "vault-status.sh does not report a sealed Vault"
    bash scripts/vault-unseal.sh > "$d/unseal.log" 2>&1 && grep -q 'sealed=false' "$d/unseal.log" \
      || fail "vault-unseal.sh did not unseal"
    grep -q 'database: SecretStore(s) Ready' "$d/unseal.log" || fail "vault-unseal.sh did not refresh ESO"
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

# --- 9. Database secrets, roles, pg_hba (Group 5, step 5c) ---------------------------------
section "9. Database: passwords from Vault (ESO), managed roles, pg_hba"
# db_secrets_consistent <cluster-render> <vault-secrets.yaml>: the names and
# settings that must match across the files, as the operator, ESO and Vault
# will use them:
#   - Cluster: initdb owner app_dev with secret galaxy-db-role-app-dev; the
#     managed roles app_dev/app_staging/app_prod: ensure present, login, no
#     superuser/createdb/createrole, passwordSecret galaxy-db-role-app-<env>
#   - every passwordSecret is the target of an ExternalSecret that reads
#     gitops-galaxy/<env>/database through the SecretStore "vault", with
#     creationPolicy Owner, deletionPolicy Retain, refreshInterval 1m, a
#     template (type basic-auth, label cnpg.io/reload "true")
#   - SecretStore: the Vault Service of the rendered vault chart, kv v2 at
#     secret/, Kubernetes auth role "database", ServiceAccount eso-vault,
#     audience = ROLE_AUDIENCE of vault-init.sh
#   - the Vault policy "database" allows each path that is read
#   - sync waves: ServiceAccount + SecretStore -2, ExternalSecrets -1, chart 0
#   - the test Job reads only galaxy-db-role-app-dev
db_secrets_consistent() {
  python3 - "$1" "$2" "$TMP/vault.yaml" <<'PY'
import re, sys, yaml
from urllib.parse import urlparse
cluster_render, secrets_file, vault_render = sys.argv[1:4]
errors = []
def err(msg): errors.append(msg)
docs = [d for d in yaml.safe_load_all(open(cluster_render)) if d]
cl = next(d for d in docs if d["kind"] == "Cluster")["spec"]
envs = ["dev", "staging", "prod"]
init = cl["bootstrap"]["initdb"]
if (init.get("database"), init.get("owner"), (init.get("secret") or {}).get("name")) != ("app_dev", "app_dev", "galaxy-db-role-app-dev"):
    err(f"initdb: want database/owner app_dev + secret galaxy-db-role-app-dev, got {init}")
roles = {r["name"]: r for r in (cl.get("managed") or {}).get("roles") or []}
if sorted(roles) != sorted(f"app_{e}" for e in envs):
    err(f"managed roles: {sorted(roles)}")
want_secret = {}
for e in envs:
    r = roles.get(f"app_{e}", {})
    attrs = {k: r.get(k) for k in ("ensure", "login", "superuser", "createdb", "createrole")}
    if attrs != {"ensure": "present", "login": True, "superuser": False, "createdb": False, "createrole": False}:
        err(f"role app_{e}: attributes {attrs}")
    want_secret[e] = (r.get("passwordSecret") or {}).get("name")
    if want_secret[e] != f"galaxy-db-role-app-{e}":
        err(f"role app_{e}: passwordSecret {want_secret[e]}")
objs = [d for d in yaml.safe_load_all(open(secrets_file)) if d]
stores = {o["metadata"]["name"]: o for o in objs if o["kind"] == "SecretStore"}
ess = {o["spec"]["target"]["name"]: o for o in objs if o["kind"] == "ExternalSecret"}
wave = lambda o: (o["metadata"].get("annotations") or {}).get("argocd.argoproj.io/sync-wave", "0")
init_sh = open("scripts/vault-init.sh").read()
audience = re.search(r"^ROLE_AUDIENCE=(\S+)", init_sh, re.M).group(1)
sa_name = re.search(r"^ROLE_SERVICE_ACCOUNT=(\S+)", init_sh, re.M).group(1)
policy = open("vault/policies/database.hcl").read()
for e in envs:
    es = ess.get(want_secret[e])
    if not es:
        err(f"no ExternalSecret writes the Secret {want_secret[e]} (role app_{e})")
        continue
    sp, t = es["spec"], es["spec"]["target"]
    name = es["metadata"]["name"]
    if sp.get("refreshInterval") != "1m": err(f"{name}: refreshInterval {sp.get('refreshInterval')}")
    if (t.get("creationPolicy"), t.get("deletionPolicy")) != ("Owner", "Retain"):
        err(f"{name}: creationPolicy/deletionPolicy {t.get('creationPolicy')}/{t.get('deletionPolicy')}")
    tpl = t.get("template")
    if not tpl:
        err(f"{name}: no template (ESO would copy ArgoCD's tracking annotation onto the Secret)")
    else:
        if tpl.get("type") != "kubernetes.io/basic-auth": err(f"{name}: template type {tpl.get('type')}")
        if (tpl.get("metadata") or {}).get("labels", {}).get("cnpg.io/reload") != "true":
            err(f"{name}: template label cnpg.io/reload is not \"true\"")
    ref = sp.get("secretStoreRef") or {}
    if (ref.get("kind"), ref.get("name")) != ("SecretStore", "vault") or "vault" not in stores:
        err(f"{name}: secretStoreRef {ref}")
    keys = {d["secretKey"]: d["remoteRef"] for d in sp.get("data") or []}
    if sorted(keys) != sorted(["username", "password", "dbname", "host", "port"]):
        err(f"{name}: keys {sorted(keys)}")
    for k, rr in keys.items():
        if rr.get("key") != f"gitops-galaxy/{e}/database" or rr.get("property") != k:
            err(f"{name}: key {k} reads {rr}")
    if f'path "secret/data/gitops-galaxy/{e}/database"' not in policy:
        err(f"vault/policies/database.hcl does not allow gitops-galaxy/{e}/database")
    if wave(es) != "-1": err(f"{name}: sync-wave {wave(es)}, want -1")
store = stores.get("vault")
if store:
    v = store["spec"]["provider"]["vault"]
    k8s = v["auth"]["kubernetes"]
    url = urlparse(v["server"])
    svc_name, svc_ns = url.hostname.split(".")[0:2]
    svcs = [d for d in yaml.safe_load_all(open(vault_render)) if d and d["kind"] == "Service"
            and d["metadata"]["name"] == svc_name and d["metadata"].get("namespace") == svc_ns]
    if not svcs or url.port not in [p["port"] for p in svcs[0]["spec"]["ports"]] or not url.hostname.endswith(".svc"):
        err(f"SecretStore server {v['server']}: no such Service/port in the vault chart render")
    if (v.get("path"), v.get("version")) != ("secret", "v2"): err(f"SecretStore path/version {v.get('path')}/{v.get('version')}")
    if (k8s.get("mountPath"), k8s.get("role")) != ("kubernetes", "database"): err(f"SecretStore auth {k8s}")
    sar = k8s.get("serviceAccountRef") or {}
    if sar.get("name") != sa_name or sar.get("audiences") != [audience]:
        err(f"SecretStore serviceAccountRef {sar}, want {sa_name} with audiences [{audience}]")
    if wave(store) != "-2": err(f"SecretStore sync-wave {wave(store)}, want -2")
sa = [d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == sa_name]
if not sa or wave(sa[0]) != "-2": err(f"ServiceAccount {sa_name}: missing or sync-wave not -2")
for d in docs:
    if d["kind"] in ("Cluster", "Database") and wave(d) != "0":
        err(f"{d['kind']}/{d['metadata']['name']}: sync-wave {wave(d)}, want 0 (after the ExternalSecrets)")
job = next(d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == "galaxy-db-test")
names = {e["valueFrom"]["secretKeyRef"]["name"] for c in job["spec"]["template"]["spec"]["containers"]
         for e in c.get("env", []) if "valueFrom" in e and "secretKeyRef" in e["valueFrom"]}
if names != {"galaxy-db-role-app-dev"}: err(f"test Job reads Secrets {names}")
for e in errors:
    print("   ", e)
sys.exit(1 if errors else 0)
PY
}
# hba_simulate <cluster-render> <configuration.go>: build pg_hba.conf the way
# the operator does (its own template from the pinned operator source, with
# the rendered user lines in place of USER-DEFINED RULES), then evaluate
# connections with PostgreSQL's rule: the FIRST matching line decides.
# Proves offline that the project lines (a) let each role into its own
# database only, and (b) can never block the operator's own access.
hba_simulate() {
  python3 - "$1" "$2" <<'PY'
import re, sys, yaml
render, conf = sys.argv[1:3]
cl = next(d for d in yaml.safe_load_all(open(render)) if d and d["kind"] == "Cluster")["spec"]
user_rules = (cl.get("postgresql") or {}).get("pg_hba") or []
if any("${" in r for r in user_rules):
    sys.exit("    ${podselector:...} lines are not simulated")
tpl = open(conf).read().split("hbaTemplateString = `", 1)[1].split("`", 1)[0]
tpl, n = re.subn(r"\{\{ range \$rule := \.UserRules \}\}.*?\{\{ end \}\}\{\{ end \}\}", lambda m: "\n".join(user_rules), tpl, flags=re.S)
tpl, m = re.subn(r"\{\{ if \.LDAPConfiguration \}\}.*?\{\{ end \}\}", "", tpl, flags=re.S)
tpl = tpl.replace("{{.DefaultAuthenticationMethod}}", "scram-sha-256")
if n != 1 or m != 1 or "{{" in tpl:
    sys.exit("    the operator's pg_hba template changed - check this simulation")
lines = [l.split() for l in tpl.splitlines() if l.strip() and not l.lstrip().startswith("#")]
def first_match(kind, ssl, user, db, replication=False):
    for f in lines:
        typ = f[0]
        if typ == "local":
            if kind != "local": continue
            dbs, users, method = f[1], f[2], f[3]
        else:
            if kind != "tcp" or (typ == "hostssl" and not ssl) or (typ == "hostnossl" and ssl): continue
            dbs, users, addr, method = f[1], f[2], f[3], f[4]
            if addr != "all": sys.exit(f"    address {addr} not simulated")
        dbs, users = dbs.split(","), users.split(",")
        if replication:
            db_ok = "replication" in dbs
        else:
            db_ok = "all" in dbs or db in dbs or ("sameuser" in dbs and db == user)
        if db_ok and ("all" in users or user in users):
            return method
    return "no-match"
cases = [
    # who                                  kind     ssl   user                     database      repl   expected
    ("app_dev -> app_dev",                 "tcp",   True, "app_dev",               "app_dev",    False, "scram-sha-256"),
    ("app_staging -> app_staging",         "tcp",   True, "app_staging",           "app_staging",False, "scram-sha-256"),
    ("app_prod -> app_prod (no TLS)",      "tcp",   False,"app_prod",              "app_prod",   False, "scram-sha-256"),
    ("app_staging -> app_prod",            "tcp",   True, "app_staging",           "app_prod",   False, "reject"),
    ("app_prod -> app_staging",            "tcp",   True, "app_prod",              "app_staging",False, "reject"),
    ("app_dev -> postgres",                "tcp",   True, "app_dev",               "postgres",   False, "reject"),
    ("app_dev -> template1",               "tcp",   False,"app_dev",               "template1",  False, "reject"),
    ("operator/admin socket postgres",     "local", False,"postgres",              "app_prod",   False, "peer"),
    ("socket app_staging (kubectl exec)",  "local", False,"app_staging",           "app_prod",   False, "peer"),
    ("metrics exporter socket",            "local", False,"cnpg_metrics_exporter", "app_dev",    False, "peer"),
    ("streaming_replica replication",      "tcp",   True, "streaming_replica",     "",           True,  "cert"),
    ("streaming_replica -> postgres",      "tcp",   True, "streaming_replica",     "postgres",   False, "cert"),
    ("pooler -> app_prod",                 "tcp",   True, "cnpg_pooler_pgbouncer", "app_prod",   False, "cert"),
    ("other role -> app_dev (default)",    "tcp",   True, "someone_else",          "app_dev",    False, "scram-sha-256"),
]
bad = 0
for who, kind, ssl, user, db, repl, want in cases:
    got = first_match(kind, ssl, user, db, repl)
    if got != want:
        print(f"    {who}: first matching line gives {got}, want {want}")
        bad = 1
sys.exit(bad)
PY
}
# mutate_cluster <render> <out> <python-expression on the Cluster spec "c">: a
# changed copy of the render, for the self-tests below.
mutate_cluster() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
c = next(d for d in docs if d["kind"] == "Cluster")["spec"]
exec(sys.argv[3])
yaml.safe_dump_all(docs, open(sys.argv[2], "w"))
PY
}
# The pg_hba template is fetched from the operator source at EXACTLY the
# version the pinned operator chart deploys (its image tag).
CNPG_OPERATOR_IMAGE_TAG="$(grep -oE 'ghcr.io/cloudnative-pg/cloudnative-pg:[0-9.]+' "$TMP/cnpg-operator.yaml" | head -1 | cut -d: -f2)"
if python3 -c 'import yaml' 2>/dev/null; then
  try "cluster render + vault-secrets.yaml + vault-init.sh + policy: roles, Secrets, store, waves consistent" \
    db_secrets_consistent "$TMP/cnpg-cluster.yaml" database/vault-secrets.yaml
  if curl -sf -m 20 -o "$TMP/configuration.go" \
       "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v${CNPG_OPERATOR_IMAGE_TAG}/pkg/postgres/configuration.go"; then
    try "pg_hba first-match simulation with the operator v$CNPG_OPERATOR_IMAGE_TAG template (14 connections)" \
      hba_simulate "$TMP/cnpg-cluster.yaml" "$TMP/configuration.go"
  else
    result 1 "pg_hba simulation: could not download the CloudNativePG v$CNPG_OPERATOR_IMAGE_TAG source"
  fi
  # Self-tests: each check must FAIL on a known-bad change.
  hba_mutations() {
    mutate_cluster "$TMP/cnpg-cluster.yaml" "$TMP/m1.yaml" 'c["postgresql"]["pg_hba"].reverse()'
    if hba_simulate "$TMP/m1.yaml" "$TMP/configuration.go" >/dev/null; then echo "    lines swapped: not detected"; return 1; fi
    mutate_cluster "$TMP/cnpg-cluster.yaml" "$TMP/m2.yaml" 'c["postgresql"]["pg_hba"].append("host all all all reject")'
    if hba_simulate "$TMP/m2.yaml" "$TMP/configuration.go" >/dev/null; then echo "    reject for all users: not detected"; return 1; fi
    mutate_cluster "$TMP/cnpg-cluster.yaml" "$TMP/m3.yaml" 'c["postgresql"]["pg_hba"][0] = "host all app_dev,app_staging,app_prod all scram-sha-256"'
    if hba_simulate "$TMP/m3.yaml" "$TMP/configuration.go" >/dev/null; then echo "    'all' instead of 'sameuser': not detected"; return 1; fi
  }
  consistency_mutations() {
    mutate_cluster "$TMP/cnpg-cluster.yaml" "$TMP/m4.yaml" 'c["managed"]["roles"][2]["superuser"] = True'
    if db_secrets_consistent "$TMP/m4.yaml" database/vault-secrets.yaml >/dev/null; then echo "    superuser role: not detected"; return 1; fi
    mutate_cluster "$TMP/cnpg-cluster.yaml" "$TMP/m5.yaml" 'del c["bootstrap"]["initdb"]["secret"]'
    if db_secrets_consistent "$TMP/m5.yaml" database/vault-secrets.yaml >/dev/null; then echo "    initdb without secret: not detected"; return 1; fi
    sed 's/deletionPolicy: Retain/deletionPolicy: Delete/' database/vault-secrets.yaml > "$TMP/m6.yaml"
    if db_secrets_consistent "$TMP/cnpg-cluster.yaml" "$TMP/m6.yaml" >/dev/null; then echo "    deletionPolicy Delete: not detected"; return 1; fi
    sed 's#key: gitops-galaxy/prod/database, property: password#key: gitops-galaxy/staging/database, property: password#' \
      database/vault-secrets.yaml > "$TMP/m7.yaml"
    if db_secrets_consistent "$TMP/cnpg-cluster.yaml" "$TMP/m7.yaml" >/dev/null; then echo "    prod reads the staging password: not detected"; return 1; fi
  }
  if [[ -s "$TMP/configuration.go" ]]; then
    try "self-test: the pg_hba simulation FAILS for swapped lines, a reject-all line, 'all' instead of 'sameuser'" hba_mutations
  fi
  try "self-test: the consistency check FAILS for a superuser role, no initdb secret, deletionPolicy Delete, a crossed Vault path" \
    consistency_mutations
else
  skip "database secrets checks: python3 with PyYAML not available"
fi

# --- 10. Three environments (Group 5, step 5d) --------------------------------------------
section "10. Environments dev / staging / prod: Applications, Vault access, quotas"
# envs_consistent <imageupdater-file> <env>|<render>|<application-file>|<images-file> ...
# For each environment, as ArgoCD, ESO and Vault will use the files:
#   - Application app-<env>: project gitops-galaxy, namespace app-<env>, the
#     chart, release name gitops-galaxy, values-<env>.yaml then
#     values-<env>-images.yaml, the SAME syncPolicy / ignoreDifferences as
#     app-dev, the two spec.info lines Jenkins fills
#   - render: APP_ENVIRONMENT=<env>, Ingress host app-<env>.192.168.0.122.nip.io,
#     one version for both images (strict X.Y.Z)
#   - Vault access: ServiceAccount = ROLE_SERVICE_ACCOUNT of vault-init.sh;
#     SecretStore role = app-<env> = the namespace (vault-init.sh binds role
#     <name> to namespace <name>), audience = ROLE_AUDIENCE, same Vault address
#     as database/vault-secrets.yaml; the ExternalSecret reads ONE path,
#     gitops-galaxy/<env>/database, which vault/policies/app-<env>.hcl allows -
#     and that policy allows NO other environment's path
#   - ExternalSecret: Owner / Retain / template basic-auth / 1m / 5 keys;
#     target Secret = the Secret the backend mounts and reads; waves -2/-1/0
#   - quota: worst case (HPA maximum + 1 surge pod per Deployment + the hook
#     Job) fits the namespace ResourceQuota (manifests/namespaces/quotas.yaml)
#   - the ImageUpdater watches ONLY app-dev and writes ONLY values-dev-images.yaml
envs_consistent() {
  python3 - "$@" <<'PY'
import fnmatch, os, re, sys, yaml
iu_file, specs = sys.argv[1], sys.argv[2:]
errors = []
def err(m): errors.append(m)
def cpu(v): v = str(v); return float(v[:-1]) / 1000 if v.endswith("m") else float(v)
def mem(v):
    v = str(v); units = {"Ki": 1 / 1024, "Mi": 1, "Gi": 1024}
    for u, f in units.items():
        if v.endswith(u): return float(v[:-2]) * f
    return float(v) / (1024 * 1024)
wave = lambda o: (o["metadata"].get("annotations") or {}).get("argocd.argoproj.io/sync-wave", "0")
init_sh = open("scripts/vault-init.sh").read()
audience = re.search(r"^ROLE_AUDIENCE=(\S+)", init_sh, re.M).group(1)
sa_name = re.search(r"^ROLE_SERVICE_ACCOUNT=(\S+)", init_sh, re.M).group(1)
db_store = next(d for d in yaml.safe_load_all(open("database/vault-secrets.yaml")) if d and d["kind"] == "SecretStore")
vault_server = db_store["spec"]["provider"]["vault"]["server"]
quotas = {d["metadata"]["namespace"]: d["spec"]["hard"] for d in yaml.safe_load_all(open("manifests/namespaces/quotas.yaml"))
          if d and d["kind"] == "ResourceQuota"}
dev_app = yaml.safe_load(open("argocd/apps/app-dev.yaml"))["spec"]
envs = [s.split("|")[0] for s in specs]
for spec in specs:
    env, render, app_file, images_file = spec.split("|")
    ns = f"app-{env}"
    # Application
    app = yaml.safe_load(open(app_file))
    a = app["spec"]
    if app["metadata"]["name"] != ns: err(f"{app_file}: name {app['metadata']['name']}")
    if a["project"] != "gitops-galaxy" or a["destination"]["namespace"] != ns:
        err(f"{app_file}: project/namespace {a['project']}/{a['destination']['namespace']}")
    if a["source"]["path"] != "charts/gitops-galaxy" or a["source"]["helm"]["releaseName"] != "gitops-galaxy":
        err(f"{app_file}: source {a['source']}")
    if a["source"]["helm"]["valueFiles"] != [f"values-{env}.yaml", f"values-{env}-images.yaml"]:
        err(f"{app_file}: valueFiles {a['source']['helm']['valueFiles']}")
    if a.get("syncPolicy") != dev_app["syncPolicy"] or a.get("ignoreDifferences") != dev_app["ignoreDifferences"]:
        err(f"{app_file}: syncPolicy / ignoreDifferences differ from app-dev")
    if [i["name"] for i in a.get("info", [])] != ["Pipeline build", "Pipeline result"]:
        err(f"{app_file}: spec.info names {[i['name'] for i in a.get('info', [])]}")
    # images file
    im = yaml.safe_load(open(images_file))
    tags = {im["backend"]["image"]["tag"], im["frontend"]["image"]["tag"]}
    if len(tags) != 1 or not re.fullmatch(r"\d+\.\d+\.\d+", next(iter(tags))):
        err(f"{images_file}: tags {tags} (one strict X.Y.Z version for both)")
    # render
    docs = [d for d in yaml.safe_load_all(open(render)) if d]
    by = lambda k: [d for d in docs if d["kind"] == k]
    deps = {d["metadata"]["name"]: d for d in by("Deployment")}
    be = deps["gitops-galaxy-backend"]["spec"]["template"]["spec"]
    be_env = {e["name"]: e for e in be["containers"][0].get("env", [])}
    if be_env.get("APP_ENVIRONMENT", {}).get("value") != env: err(f"{ns}: APP_ENVIRONMENT {be_env.get('APP_ENVIRONMENT')}")
    hosts = [r["host"] for i in by("Ingress") for r in i["spec"]["rules"]]
    if hosts != [f"{ns}.192.168.0.122.nip.io"]: err(f"{ns}: Ingress hosts {hosts}")
    sas, stores, ess = by("ServiceAccount"), by("SecretStore"), by("ExternalSecret")
    if [s["metadata"]["name"] for s in sas] != [sa_name] or sas[0].get("automountServiceAccountToken") is not False:
        err(f"{ns}: ServiceAccount(s) {[s['metadata']['name'] for s in sas]} (want {sa_name}, no token mount)")
    if len(stores) != 1 or len(ess) != 1:
        err(f"{ns}: want 1 SecretStore + 1 ExternalSecret, got {len(stores)} + {len(ess)}"); continue
    v = stores[0]["spec"]["provider"]["vault"]; k8s = v["auth"]["kubernetes"]
    role = k8s.get("role")
    if role != ns: err(f"{ns}: SecretStore role {role} (Vault binds role <name> to namespace <name>: want {ns})")
    if (k8s.get("serviceAccountRef") or {}) != {"name": sa_name, "audiences": [audience]}:
        err(f"{ns}: serviceAccountRef {k8s.get('serviceAccountRef')}")
    if (v.get("server"), v.get("path"), v.get("version"), k8s.get("mountPath")) != (vault_server, "secret", "v2", "kubernetes"):
        err(f"{ns}: SecretStore server/path/version/mount {v.get('server')}/{v.get('path')}/{v.get('version')}/{k8s.get('mountPath')}")
    es = ess[0]; sp = es["spec"]; t = sp["target"]
    paths = {d["remoteRef"]["key"] for d in sp.get("data") or []}
    if sp.get("dataFrom"): err(f"{ns}: ExternalSecret uses dataFrom (reads more than the listed keys)")
    if paths != {f"gitops-galaxy/{env}/database"}: err(f"{ns}: ExternalSecret reads {sorted(paths)}, want ONLY gitops-galaxy/{env}/database")
    try:
        policy = open(f"{os.environ.get('POLICY_DIR', 'vault/policies')}/{role}.hcl").read()
    except OSError:
        err(f"{ns}: no policy vault/policies/{role}.hcl"); policy = ""
    allowed = re.findall(r'^path "([^"]+)"', policy, re.M)
    may = lambda p: any(fnmatch.fnmatchcase(f"secret/data/{p}", g) for g in allowed)
    for p in paths:
        if not may(p): err(f"{ns}: policy {role} does not allow {p}")
    for other in envs:
        if other != env and may(f"gitops-galaxy/{other}/database"):
            err(f"{ns}: policy {role} also allows gitops-galaxy/{other}/database")
    if sorted(d["secretKey"] for d in sp["data"]) != sorted(["username", "password", "dbname", "host", "port"]):
        err(f"{ns}: ExternalSecret keys {[d['secretKey'] for d in sp['data']]}")
    if (sp.get("refreshInterval"), t.get("creationPolicy"), t.get("deletionPolicy")) != ("1m", "Owner", "Retain"):
        err(f"{ns}: refreshInterval/creationPolicy/deletionPolicy {sp.get('refreshInterval')}/{t.get('creationPolicy')}/{t.get('deletionPolicy')}")
    if (t.get("template") or {}).get("type") != "kubernetes.io/basic-auth": err(f"{ns}: no template with type basic-auth")
    used = {vol["secret"]["secretName"] for vol in be.get("volumes", []) if "secret" in vol}
    used |= {e["valueFrom"]["secretKeyRef"]["name"] for e in be_env.values() if "secretKeyRef" in (e.get("valueFrom") or {})}
    if used != {t["name"]}: err(f"{ns}: backend reads Secrets {used}, ExternalSecret writes {t['name']}")
    if (wave(sas[0]), wave(stores[0]), wave(es)) != ("-2", "-2", "-1"): err(f"{ns}: sync waves SA/store/ES {wave(sas[0])}/{wave(stores[0])}/{wave(es)}")
    if any(wave(d) != "0" for d in deps.values()): err(f"{ns}: a Deployment is not in wave 0")
    # quota: worst case
    hpa_max = {h["spec"]["scaleTargetRef"]["name"]: h["spec"]["maxReplicas"] for h in by("HorizontalPodAutoscaler")}
    tot = {"pods": 0, "requests.cpu": 0, "requests.memory": 0, "limits.cpu": 0, "limits.memory": 0}
    low = dict(tot)
    def add(target, podspec, n):
        target["pods"] += n
        for c in podspec["containers"] + podspec.get("initContainers", []):
            r = c.get("resources") or {}
            target["requests.cpu"] += n * cpu(r["requests"]["cpu"]); target["requests.memory"] += n * mem(r["requests"]["memory"])
            target["limits.cpu"] += n * cpu(r["limits"]["cpu"]); target["limits.memory"] += n * mem(r["limits"]["memory"])
    for name, d in deps.items():
        surge = d["spec"]["strategy"]["rollingUpdate"]["maxSurge"]
        base = d["spec"]["replicas"]
        add(low, d["spec"]["template"]["spec"], base)
        add(tot, d["spec"]["template"]["spec"], hpa_max.get(name, base) + int(surge))
    for j in by("Job"):
        add(tot, j["spec"]["template"]["spec"], 1)
    q = quotas[ns]
    limit = {"pods": float(q["pods"]), "requests.cpu": cpu(q["requests.cpu"]), "requests.memory": mem(q["requests.memory"]),
             "limits.cpu": cpu(q["limits.cpu"]), "limits.memory": mem(q["limits.memory"])}
    fmt = lambda d: f"pods {d['pods']:.0f}, requests {d['requests.cpu'] * 1000:.0f}m/{d['requests.memory']:.0f}Mi, limits {d['limits.cpu'] * 1000:.0f}m/{d['limits.memory']:.0f}Mi"
    print(f"    {ns}: normal {fmt(low)}")
    print(f"    {ns}: worst  {fmt(tot)}  (quota {fmt(limit)})")
    for k in tot:
        if tot[k] > limit[k] + 1e-9: err(f"{ns}: worst case {k} {tot[k]:g} > quota {limit[k]:g}")
# Image Updater scope
iu = yaml.safe_load(open(iu_file))["spec"]
patterns = [r["namePattern"] for r in iu["applicationRefs"]]
target = iu["writeBackConfig"]["gitConfig"]["writeBackTarget"]
if patterns != ["app-dev"]: err(f"ImageUpdater applicationRefs {patterns}, want only app-dev")
if not target.endswith("/values-dev-images.yaml"): err(f"ImageUpdater writes {target}")
for e in errors:
    print("   ", e)
sys.exit(1 if errors else 0)
PY
}
env_specs() {   # the arguments of envs_consistent for the real files
  local env
  for env in dev staging prod; do
    printf '%s\n' "$env|$TMP/app-$env.yaml|argocd/apps/app-$env.yaml|$CHART/values-$env-images.yaml"
  done
}
if python3 -c 'import yaml' 2>/dev/null; then
  mapfile -t ENV_SPECS < <(env_specs)
  try "app-dev/staging/prod: Applications, versions, Vault role/SA/path/policy, ESO settings, quota worst case, Image Updater only app-dev" \
    envs_consistent argocd/image-updater/app-dev.yaml "${ENV_SPECS[@]}"
  # Self-tests: each change below must make the check FAIL.
  # render_with <env> <out> <sed-expression on values-<env>.yaml>
  render_with() {
    sed "$3" "$CHART/values-$1.yaml" > "$TMP/mut-values.yaml"
    helm template gitops-galaxy "$CHART" -n "app-$1" -f "$TMP/mut-values.yaml" \
      -f "$CHART/values-$1-images.yaml" --skip-tests > "$2"
  }
  # expect_fail <label> <envs_consistent arguments...>
  expect_fail() {
    local label="$1"; shift
    if envs_consistent "$@" >/dev/null; then echo "    not detected: $label"; return 1; fi
  }
  env_mutations() {
    local spec_staging spec_prod
    spec_staging="staging|$TMP/m-staging.yaml|argocd/apps/app-staging.yaml|$CHART/values-staging-images.yaml"
    spec_prod="prod|$TMP/m-prod.yaml|argocd/apps/app-prod.yaml|$CHART/values-prod-images.yaml"
    render_with staging "$TMP/m-staging.yaml" 's#vaultPath: gitops-galaxy/staging/database#vaultPath: gitops-galaxy/prod/database#'
    expect_fail "staging reads the prod path" argocd/image-updater/app-dev.yaml "${ENV_SPECS[0]}" "$spec_staging" "${ENV_SPECS[2]}" || return 1
    render_with staging "$TMP/m-staging.yaml" 's#vaultRole: app-staging#vaultRole: app-prod#'
    expect_fail "staging uses the Vault role app-prod" argocd/image-updater/app-dev.yaml "${ENV_SPECS[0]}" "$spec_staging" "${ENV_SPECS[2]}" || return 1
    render_with prod "$TMP/m-prod.yaml" 's#maxReplicas: 4#maxReplicas: 9#'
    expect_fail "prod HPA beyond the quota" argocd/image-updater/app-dev.yaml "${ENV_SPECS[0]}" "${ENV_SPECS[1]}" "$spec_prod" || return 1
    sed 's#namePattern: app-dev#namePattern: "app-*"#' argocd/image-updater/app-dev.yaml > "$TMP/m-iu.yaml"
    expect_fail "Image Updater watching app-*" "$TMP/m-iu.yaml" "${ENV_SPECS[@]}" || return 1
    # A widened policy - on a copy of vault/policies/, never the real files.
    mkdir -p "$TMP/policies"; cp vault/policies/*.hcl "$TMP/policies/"
    printf '\npath "secret/data/gitops-galaxy/prod/*" {\n  capabilities = ["read"]\n}\n' >> "$TMP/policies/app-staging.hcl"
    POLICY_DIR="$TMP/policies" expect_fail "policy app-staging widened to prod" argocd/image-updater/app-dev.yaml "${ENV_SPECS[@]}"
  }
  try "self-test: the environment check FAILS for staging->prod path, role app-prod in staging, prod over quota, Image Updater on app-*, widened policy" \
    env_mutations
else
  skip "environment checks: python3 with PyYAML not available"
fi

# --- 11. Promotion dev -> staging -> prod (step 5e) -----------------------------------------
section "11. Promotion dev -> staging -> prod: ci/gitops.sh promote/restore, Jenkinsfile, demos"
# promote_cases [gitops.sh]: ci/gitops.sh promote/restore against a throw-away
# bare repository with a copy of the seven files it reads/writes. The script
# path is an argument so the self-tests below can run a changed copy.
# Runs in a subshell ( ... ): its exported test variables stay inside.
promote_cases() (
  local gs="${1:-ci/gitops.sh}" work="$TMP/promote-work" bare="$TMP/promote-bare.git" f out
  rm -rf "$work" "$bare" "$TMP/promote-clone" "$TMP/promote-human"
  for f in argocd/image-updater/app-dev.yaml argocd/apps/app-{dev,staging,prod}.yaml \
           charts/gitops-galaxy/values-{dev,staging,prod}-images.yaml; do
    mkdir -p "$work/$(dirname "$f")"; cp "$f" "$work/$f"
  done
  # Start: dev passed 2.0.1, staging and prod run 2.0.0.
  setv() { sed -i "s/tag: \"[^\"]*\"/tag: \"$2\"/" "$work/charts/gitops-galaxy/values-$1-images.yaml"; }
  setr() { python3 - "$work/argocd/apps/app-$1.yaml" "$2" <<'PY'
import re, sys
p, v = sys.argv[1], sys.argv[2]
s, n = re.subn(r'(- name: Pipeline result\n\s+value: ).*', lambda m: m.group(1) + '"' + v + '"', open(p).read())
assert n == 1
open(p, "w").write(s)
PY
  }
  setv dev 2.0.1; setv staging 2.0.0; setv prod 2.0.0
  setr dev "SUCCESS: 2.0.1 live"; setr staging "SUCCESS: 2.0.0 live on staging"; setr prod "SUCCESS: 2.0.0 live on prod"
  git -C "$work" init --quiet -b main
  git -C "$work" -c user.name=test -c user.email=test@test add .
  git -C "$work" -c user.name=test -c user.email=test@test commit --quiet -m "start"
  git clone --quiet --bare "$work" "$bare"
  export REPO_URL="file://$bare" GIT_USERNAME=unused GIT_PASSWORD=unused \
         BOT_NAME=jenkins-gitops-galaxy BOT_EMAIL=jenkins@gitops-galaxy.local GITOPS_DIR="$TMP/promote-clone"
  head_of() { git -C "$bare" rev-parse main; }
  files_of() { git -C "$bare" show --name-only --format= main | sort | xargs; }
  # promote_to <env> <version> [extra args]
  promote_to() {
    bash "$gs" promote --env "$1" --version "$2" --build "#7 version $2" \
      --result "PROMOTING: $2 to $1" --message "ci(jenkins): promote $2 to $1 (build #7)"
  }
  [[ "$(bash "$gs" images staging)" == "2.0.0 2.0.0" ]] || { echo "    images staging"; return 1; }
  [[ "$(bash "$gs" images)" == "2.0.1 2.0.1" ]] || { echo "    images (default dev)"; return 1; }
  local start; start="$(head_of)"
  # Refused: not the version dev runs / prod before staging / dev result not a pass.
  if promote_to staging 2.0.9 >/dev/null 2>"$TMP/p-err.txt"; then echo "    2.0.9 (not in dev) must be refused"; return 1; fi
  grep -q "REFUSED: 2.0.9 has not passed dev" "$TMP/p-err.txt" || { echo "    unclear refusal: $(cat "$TMP/p-err.txt")"; return 1; }
  if promote_to prod 2.0.1 >/dev/null 2>"$TMP/p-err.txt"; then echo "    prod before staging must be refused"; return 1; fi
  grep -q "REFUSED: 2.0.1 has not passed staging" "$TMP/p-err.txt" || { echo "    unclear refusal (prod): $(cat "$TMP/p-err.txt")"; return 1; }
  if bash "$gs" promote --env dev --version 2.0.1 --build b --result r --message m >/dev/null 2>&1; then
    echo "    promote --env dev must be refused (dev belongs to the Image Updater)"; return 1; fi
  git clone --quiet "$bare" "$TMP/promote-human"
  python3 - "$TMP/promote-human/argocd/apps/app-dev.yaml" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
assert '"SUCCESS: 2.0.1 live"' in s
open(p, "w").write(s.replace('"SUCCESS: 2.0.1 live"', '"FAILED: 2.0.1 - rolling back"'))
PY
  git -C "$TMP/promote-human" -c user.name=test -c user.email=test@test commit --quiet -am "dev result: failed"
  git -C "$TMP/promote-human" push --quiet origin HEAD:main
  if promote_to staging 2.0.1 >/dev/null 2>"$TMP/p-err.txt"; then echo "    dev result FAILED must be refused"; return 1; fi
  grep -q 'app-dev "Pipeline result" is' "$TMP/p-err.txt" || { echo "    unclear refusal (result): $(cat "$TMP/p-err.txt")"; return 1; }
  git -C "$TMP/promote-human" -c user.name=test -c user.email=test@test revert --no-edit --quiet HEAD >/dev/null
  git -C "$TMP/promote-human" push --quiet origin HEAD:main
  [[ "$(git -C "$bare" log --format=%an main | grep -c jenkins-gitops-galaxy || true)" == 0 ]] \
    || { echo "    a refused promotion wrote a commit"; return 1; }
  # Promote 2.0.1 to staging: one commit, only staging's two files.
  out="$(promote_to staging 2.0.1 2>/dev/null)" || { echo "    promote staging"; return 1; }
  [[ "$out" == "2.0.0|$(git -C "$bare" rev-parse --short=7 main)" ]] || { echo "    promote staging output: '$out'"; return 1; }
  [[ "$(files_of)" == "argocd/apps/app-staging.yaml charts/gitops-galaxy/values-staging-images.yaml" ]] \
    || { echo "    promote staging touched: $(files_of)"; return 1; }
  [[ "$(bash "$gs" images staging)" == "2.0.1 2.0.1" ]] || { echo "    staging tags"; return 1; }
  [[ "$(bash "$gs" images prod)" == "2.0.0 2.0.0" && "$(bash "$gs" images)" == "2.0.1 2.0.1" ]] \
    || { echo "    dev/prod changed"; return 1; }
  [[ "$(git -C "$bare" log -1 --format='%an|%s' main)" == "jenkins-gitops-galaxy|ci(jenkins): promote 2.0.1 to staging (build #7) [skip ci]" ]] \
    || { echo "    commit author/title: $(git -C "$bare" log -1 --format='%an|%s' main)"; return 1; }
  git -C "$bare" show main:charts/gitops-galaxy/values-staging-images.yaml > "$TMP/p-staging-images.yaml"
  diff <(grep '^#' charts/gitops-galaxy/values-staging-images.yaml) <(grep '^#' "$TMP/p-staging-images.yaml") >/dev/null \
    || { echo "    header comment of values-staging-images.yaml changed"; return 1; }
  # Prod is still refused: staging's result is "PROMOTING", not a pass.
  if promote_to prod 2.0.1 >/dev/null 2>&1; then echo "    prod before the staging result must be refused"; return 1; fi
  # The staging result, then prod.
  bash "$gs" record --env staging --build "#7 version 2.0.1" --result "SUCCESS: 2.0.1 live on staging (promoted from dev)" \
    --message "ci(jenkins): app-staging runs 2.0.1 (build #7)" >/dev/null 2>&1 || { echo "    record staging"; return 1; }
  [[ "$(files_of)" == "argocd/apps/app-staging.yaml" ]] || { echo "    record staging touched: $(files_of)"; return 1; }
  if bash "$gs" record --env staging --ignore 2.0.1 --build b --result r --message m >/dev/null 2>&1; then
    echo "    record --env staging --ignore must be refused"; return 1; fi
  if bash "$gs" rollback --env staging --failed 2.0.1 --build b --result r --message m x y >/dev/null 2>&1; then
    echo "    rollback --env staging must be refused (restore is for staging/prod)"; return 1; fi
  git -C "$bare" show main:charts/gitops-galaxy/values-prod-images.yaml > "$TMP/p-prod-before.yaml"
  out="$(promote_to prod 2.0.1 2>/dev/null)" || { echo "    promote prod"; return 1; }
  [[ "$out" == "2.0.0|$(git -C "$bare" rev-parse --short=7 main)" ]] || { echo "    promote prod output: '$out'"; return 1; }
  [[ "$(files_of)" == "argocd/apps/app-prod.yaml charts/gitops-galaxy/values-prod-images.yaml" ]] \
    || { echo "    promote prod touched: $(files_of)"; return 1; }
  # Restore prod (the promotion failed): back to EXACTLY the file before.
  if bash "$gs" restore --env prod --to 2.0.0 --failed 2.0.7 --build b --result r --message m >/dev/null 2>"$TMP/p-err.txt"; then
    echo "    restore of a version prod does not run must be refused"; return 1; fi
  grep -q "REFUSED" "$TMP/p-err.txt" || { echo "    unclear restore refusal: $(cat "$TMP/p-err.txt")"; return 1; }
  out="$(bash "$gs" restore --env prod --to 2.0.0 --failed 2.0.1 --build "#7 version 2.0.1" \
        --result "FAILED: 2.0.1 on prod - rolling back to 2.0.0" \
        --message "ci(jenkins): roll back app-prod to 2.0.0 (2.0.1 failed)" 2>/dev/null)" || { echo "    restore prod"; return 1; }
  [[ "$out" == "2.0.0|$(git -C "$bare" rev-parse --short=7 main)|new" ]] || { echo "    restore output: '$out'"; return 1; }
  git -C "$bare" show main:charts/gitops-galaxy/values-prod-images.yaml | diff -q "$TMP/p-prod-before.yaml" - >/dev/null \
    || { echo "    restore: values-prod-images.yaml is not the file before the promotion"; return 1; }
  [[ "$(files_of)" == "argocd/apps/app-prod.yaml charts/gitops-galaxy/values-prod-images.yaml" ]] \
    || { echo "    restore touched: $(files_of)"; return 1; }
  [[ "$(git -C "$bare" log -1 --format='%an|%s' main)" == "jenkins-gitops-galaxy|ci(jenkins): roll back app-prod to 2.0.0 (2.0.1 failed) [skip ci]" ]] \
    || { echo "    restore author/title"; return 1; }
  out="$(bash "$gs" restore --env prod --to 2.0.0 --failed 2.0.1 --build "#7 version 2.0.1" \
        --result "FAILED: 2.0.1 on prod - rolling back to 2.0.0" --message "again" 2>&1 >/dev/null)"
  grep -q "nothing changed" <<<"$out" || { echo "    restore again should change nothing"; return 1; }
  # Promoting what the environment already has: previous = the same version.
  [[ "$(promote_to staging 2.0.1 2>/dev/null | cut -d'|' -f1)" == "2.0.1" ]] || { echo "    promote again: previous"; return 1; }
  # Every pipeline commit: bot author and [skip ci] in the title.
  ! grep -v '^test|' <<<"$(git -C "$bare" log --format='%an|%s' "$start..main")" | grep -v '^jenkins-gitops-galaxy|.*\[skip ci\]$' >/dev/null \
    || { echo "    a pipeline commit without bot author or [skip ci]:"; git -C "$bare" log --format='      %an|%s' "$start..main"; return 1; }
  # For the loop guard test: the pipeline's commits (author, full message).
  git -C "$bare" log --author=jenkins-gitops-galaxy --format='%an%x1f%B%x1e' main > "$TMP/promote-commits.txt"
  # The edited files are still valid objects.
  for f in app-staging app-prod; do
    git -C "$bare" show "main:argocd/apps/$f.yaml" > "$TMP/p-$f.yaml"
    kconform -schema-location default -schema-location "$CRD_SCHEMAS" "$TMP/p-$f.yaml" >/dev/null \
      || { echo "    edited $f fails kubeconform"; return 1; }
  done
  if command -v yamllint >/dev/null; then
    yamllint -s -c .yamllint.yaml "$TMP/p-app-staging.yaml" "$TMP/p-app-prod.yaml" "$TMP/p-staging-images.yaml" \
      || { echo "    edited files fail yamllint"; return 1; }
  fi
)
try "ci/gitops.sh promote/restore: refuses a version dev (or staging) did not pass, writes only the env's 2 files, header kept, both tags, [skip ci], bot author, restore = the file before" \
  promote_cases

# ci/argocd.sh running (the promotion gate) with a fake argocd CLI that answers
# "argocd app get" with a list of states, one per call (the last one repeats).
# running_cases [argocd.sh]: the script path is an argument for the self-test.
running_cases() (
  local as="${1:-ci/argocd.sh}" d="$TMP/fake-argocd" out rc t0
  rm -rf "$d"; mkdir -p "$d/bin"
  cat > "$d/bin/argocd" <<'SH'
#!/bin/sh
n=$(cat "$FAKE_DIR/calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_DIR/calls"
f="$FAKE_DIR/state-$n.json"; [ -f "$f" ] || f="$(ls "$FAKE_DIR"/state-*.json | sort -V | tail -n 1)"
cat "$f"
SH
  chmod 755 "$d/bin/argocd"
  # app_state <n> <health> <images "a,b"> [hpa health]
  app_state() {
    python3 - "$d/state-$1.json" "$2" "$3" "${4:-Healthy}" <<'PY'
import json, sys
out, health, images, hpa = sys.argv[1:5]
res = [{"kind": "Deployment", "name": "gitops-galaxy-frontend", "health": {"status": "Healthy"}},
       {"kind": "HorizontalPodAutoscaler", "name": "gitops-galaxy-frontend",
        "health": {"status": hpa, **({"message": "failed to get cpu utilization: missing request"} if hpa != "Healthy" else {})}}]
json.dump({"status": {"sync": {"status": "Synced"}, "health": {"status": health},
                      "operationState": {"phase": "Succeeded"},
                      "summary": {"images": [f"zeek14/galaxy-{c}:{v}" for v in images.split(",") for c in ("backend", "frontend")]},
                      "resources": res}}, open(out, "w"))
PY
  }
  export FAKE_DIR="$d" PATH="$d/bin:$PATH" ARGOCD_SERVER=fake ARGOCD_AUTH_TOKEN=fake \
         IMAGE_REPO_PREFIX=zeek14/galaxy JQ=jq RUNNING_POLL_SECONDS=0.2 STATE_FILE="$d/state.txt"
  # 1. Progressing (HPA without metrics) for 3 reads, then Healthy: PASS.
  rm -f "$d"/state-*.json "$d/calls"
  app_state 1 Progressing 1.0.13 Progressing; app_state 2 Progressing 1.0.13 Progressing
  app_state 3 Progressing 1.0.13 Progressing; app_state 4 Healthy 1.0.13
  bash "$as" running app-dev 1.0.13 10 >"$d/out.txt" 2>&1 || { echo "    Progressing -> Healthy: should pass"; sed 's/^/      /' "$d/out.txt"; return 1; }
  [[ "$(cat "$d/calls")" -ge 4 ]] || { echo "    passed without waiting for Healthy"; return 1; }
  # 2. Wrong version, Synced: fails at once (1 read), the state says why.
  rm -f "$d"/state-*.json "$d/calls" "$d/state.txt"; app_state 1 Healthy 1.0.12
  t0=$SECONDS; rc=0; bash "$as" running app-dev 1.0.13 20 >"$d/out.txt" 2>&1 || rc=$?
  [[ "$rc" -eq 1 && $((SECONDS - t0)) -le 2 && "$(cat "$d/calls")" -eq 1 ]] || { echo "    wrong version: rc $rc, $((SECONDS - t0)) s, $(cat "$d/calls") reads (want rc 1, fast, 1 read)"; return 1; }
  grep -q "app-dev runs 1.0.12, not 1.0.13" "$d/state.txt" || { echo "    wrong version: state file: $(cat "$d/state.txt" 2>/dev/null)"; return 1; }
  # 3. During a rollout (old + new images) it waits, it does not refuse.
  rm -f "$d"/state-*.json "$d/calls"; app_state 1 Progressing 1.0.12,1.0.13 Progressing; app_state 2 Healthy 1.0.13
  bash "$as" running app-dev 1.0.13 10 >/dev/null 2>&1 || { echo "    rollout (both versions) -> Healthy: should pass"; return 1; }
  # 4. Stays Progressing: fails at the timeout, with the exact state.
  rm -f "$d"/state-*.json "$d/calls" "$d/state.txt"; app_state 1 Progressing 1.0.13 Progressing
  t0=$SECONDS; rc=0; bash "$as" running app-dev 1.0.13 2 >"$d/out.txt" 2>&1 || rc=$?
  [[ "$rc" -eq 1 && $((SECONDS - t0)) -ge 2 ]] || { echo "    stays Progressing: rc $rc after $((SECONDS - t0)) s (want 1 after the 2 s timeout)"; return 1; }
  out="$(cat "$d/state.txt" 2>/dev/null)"
  [[ "$out" == "app-dev not Synced + Healthy on 1.0.13 after 2 s: sync=Synced health=Progressing operation=Succeeded images=1.0.13; not healthy: HorizontalPodAutoscaler/gitops-galaxy-frontend Progressing (failed to get cpu utilization: missing request)" ]] \
    || { echo "    timeout state: '$out'"; return 1; }
  grep -q "^REFUSED: $out" "$d/out.txt" || { echo "    the REFUSED line is not printed"; return 1; }
)
running_mutation() {
  local m="$TMP/mut-argocd"
  mkdir -p "$m"
  # The old single-shot gate: one read, no waiting.
  # shellcheck disable=SC2016  # literal text of ci/argocd.sh
  sed 's/local app="$1" version="$2" timeout="${3:-180}"/local app="$1" version="$2" timeout=0/' ci/argocd.sh > "$m/argocd.sh"
  grep -q 'timeout=0 start' "$m/argocd.sh" || { echo "    mutation not applied"; return 1; }
  if running_cases "$m/argocd.sh" >/dev/null 2>&1; then echo "    not detected: single-shot gate"; return 1; fi
}
try "ci/argocd.sh running (promotion gate, fake argocd): waits Progressing -> Healthy, waits during a rollout, wrong version fails at once, timeout reports the exact state" \
  running_cases
try "self-test: that check FAILS for a single-shot gate (no waiting - build #38)" running_mutation

# Self-tests: a changed copy of ci/gitops.sh must make promote_cases FAIL.
# (The patterns below are literal text of ci/gitops.sh - no shell expansion meant.)
# shellcheck disable=SC2016
promote_mutations() {
  local m="$TMP/mut/ci"
  mkdir -p "$m"; cp ci/rollback-target.sh "$m/"
  sed 's/if \[\[ -n "\$P_GATE" \]\]; then "\$P_GATE" || return 1; fi/: no gate/' ci/gitops.sh > "$m/gitops.sh"
  ! grep -q '"$P_GATE" || return 1' "$m/gitops.sh" || { echo "    mutation 1 not applied"; return 1; }
  if promote_cases "$m/gitops.sh" >/dev/null 2>&1; then echo "    not detected: promotion gate removed"; return 1; fi
  sed 's#IMAGES_FILE="charts/gitops-galaxy/values-\$1-images.yaml"#IMAGES_FILE="charts/gitops-galaxy/values-dev-images.yaml"#' ci/gitops.sh > "$m/gitops.sh"
  ! grep -q 'values-$1-images' "$m/gitops.sh" || { echo "    mutation 2 not applied"; return 1; }
  if promote_cases "$m/gitops.sh" >/dev/null 2>&1; then echo "    not detected: promote writes values-dev-images.yaml"; return 1; fi
  sed 's/\[\[ "\$P_MESSAGE" == \*"\[skip ci\]"\* \]\] || P_MESSAGE=.*/: no skip ci/' ci/gitops.sh > "$m/gitops.sh"
  if promote_cases "$m/gitops.sh" >/dev/null 2>&1; then echo "    not detected: commits without [skip ci]"; return 1; fi
}
try "self-test: promote_cases FAILS for a gitops.sh without the promotion gate, writing values-dev-images.yaml, without [skip ci]" \
  promote_mutations

# The loop guard rule (Groovy, cut out of the Jenkinsfile) on the REAL commits
# promote_cases made: skipped as bot commits, and - if the author were a person -
# still skipped by "[skip ci]" in the title (two independent guards).
promotion_loop_guard() {
  local jf="${1:-Jenkinsfile}" t="$TMP/promotion-guard.groovy"
  [[ -s "$TMP/promote-commits.txt" ]] || { echo "    no promotion commits (promote_cases did not run)"; return 1; }
  sed -n '/^\/\/ --- loop guard rule: begin/,/^\/\/ --- loop guard rule: end/p' "$jf" > "$t"
  cat >> "$t" <<GROOVY
List bots = 'argocd-image-updater,jenkins-gitops-galaxy'.tokenize(',')
String all = new File('$TMP/promote-commits.txt').getText('UTF-8')
int n = 0, bad = 0
for (String rec in all.split('\u001e')) {
    if (!rec.trim()) continue
    def parts = rec.trim().split('\u001f', 2)
    String author = parts[0], message = parts[1]
    String asBot = loopGuardVerdict(author, message, bots)
    String asPerson = loopGuardVerdict('a-person', message, bots)
    if (asBot != 'bot author - no build' || asPerson != '[skip ci] in the title - no build') {
        println "    \${author}: '\${firstLine(message)}' -> '\${asBot}' / as a person: '\${asPerson}'"
        bad++
    }
    n++
}
if (bad || n < 4) { println "    \${bad} of \${n} promotion commits would start a build"; System.exit(1) }
println "    \${n} promotion/restore/record commits: all skipped"
GROOVY
  groovy-run "$t"
}
loop_guard_mutation() {
  sed "s/contains('\[skip ci\]')/contains('[never]')/g" Jenkinsfile > "$TMP/Jenkinsfile.mut"
  if promotion_loop_guard "$TMP/Jenkinsfile.mut" >/dev/null 2>&1; then echo "    not detected: loop guard without the [skip ci] rule"; return 1; fi
}
if command -v groovy-run >/dev/null; then
  try "loop guard rule (Groovy, from the Jenkinsfile) skips every real promotion commit: bot author AND [skip ci] in the title" promotion_loop_guard
  try "self-test: that check FAILS when the loop guard loses its [skip ci] rule" loop_guard_mutation
else
  skip "promotion loop guard: groovy-run not installed (scripts/install-tools.sh --groovy)"
fi

# Names that must match: every params.X in the Jenkinsfile is a parameter of the
# job (jenkins-casc.yaml, Job DSL) and the other way round; the hosts the pipeline
# checks are the Ingress hosts of values-<env>.yaml; app-<env> Application files exist.
# promotion_names [Jenkinsfile] [jenkins-casc.yaml]
promotion_names() {
  python3 - "${1:-Jenkinsfile}" "${2:-manifests/cicd/jenkins-casc.yaml}" <<'PY'
import re, sys, yaml
jf_path, casc_path = sys.argv[1:3]
jf = open(jf_path).read()
casc = yaml.safe_load(yaml.safe_load(open(casc_path))["data"]["casc.yaml"])
dsl = casc["jobs"][0]["script"]
defined = set(re.findall(r"(?:booleanParam|stringParam)\('([A-Z_0-9]+)'", dsl))
used = set(re.findall(r"params\.([A-Z_0-9]+)", jf))
errors = []
for p in sorted(used - defined):
    errors.append(f"params.{p} is used in the Jenkinsfile but not defined in jenkins-casc.yaml")
for p in sorted(defined - used):
    errors.append(f"parameter {p} is defined in jenkins-casc.yaml but not used in the Jenkinsfile")
m = re.search(r"booleanParam\('PROMOTE_TO_PROD',\s*(true|false)", dsl)
if not m or m.group(1) != "true":
    errors.append("PROMOTE_TO_PROD must default to true")
env = dict(re.findall(r"^\s+([A-Z_0-9]+)\s+= '([^']*)'", jf, re.M))
for e in ("dev", "staging", "prod"):
    host = yaml.safe_load(open(f"charts/gitops-galaxy/values-{e}.yaml"))["ingress"]["host"]
    if host != f"app-{e}.{env.get('APP_DOMAIN', '?')}":
        errors.append(f"app-{e}.APP_DOMAIN ({env.get('APP_DOMAIN')}) is not the Ingress host {host}")
if env.get("SMOKE_HOST") != f"app-dev.{env.get('APP_DOMAIN')}":
    errors.append("SMOKE_HOST is not app-dev.APP_DOMAIN")
for stage in ("Promote to staging", "Promote to prod"):
    if f"stage('{stage}')" not in jf:
        errors.append(f"stage '{stage}' missing")
for e in errors:
    print("   ", e)
raise SystemExit(1 if errors else 0)
PY
}
names_mutation() {
  sed "s/booleanParam('PROMOTE_TO_PROD', true/booleanParam('PROMOTE_TO_PRODUCTION', true/" \
    manifests/cicd/jenkins-casc.yaml > "$TMP/casc.mut.yaml"
  if promotion_names Jenkinsfile "$TMP/casc.mut.yaml" >/dev/null; then echo "    not detected: parameter renamed in jenkins-casc.yaml"; return 1; fi
}
try "names match: job parameters (jenkins-casc.yaml) = params.* in the Jenkinsfile, PROMOTE_TO_PROD default true, app-<env>.APP_DOMAIN = Ingress hosts" \
  promotion_names
try "self-test: that check FAILS for a renamed parameter" names_mutation

# The read-only status demos reach their summary when every lookup fails (a
# missing object, a sealed Vault, no cluster): fake kubectl/vault/argocd/curl/
# crane that always fail. Expected: exit 1, "RESULT: FAIL" printed, no hang.
# argocd-status.sh / jenkins-status.sh are not run here: they wait up to 60 s per item.
demos_survive_failures() {
  local fake="$TMP/fail-all/bin" d out rc
  mkdir -p "$fake"
  for t in kubectl vault argocd curl crane; do
    printf '#!/bin/sh\necho "Error from server (NotFound): fake %s for validate.sh" >&2\nexit 1\n' "$t" > "$fake/$t"
    chmod 755 "$fake/$t"
  done
  for d in envs-status db-secrets vault-status db-status image-updater-status; do
    rc=0
    out="$(PATH="$fake:$PATH" DEMO_SYNC_WAIT=1 timeout 60 bash "scripts/demo/$d.sh" 2>&1 </dev/null)" || rc=$?
    if [[ "$rc" -ne 1 ]] || ! grep -q "RESULT: FAIL" <<<"$out"; then
      echo "    $d.sh: exit $rc, summary lines $(grep -c 'RESULT:' <<<"$out" || true) - it stopped before the summary"
      return 1
    fi
  done
}
# Self-test: the old unguarded line in a copy of envs-status.sh aborts it early.
demos_mutation() {
  local m="$TMP/demo-mut"
  mkdir -p "$m/scripts/demo"
  cp scripts/demo/lib.sh scripts/demo/image-lib.sh "$m/scripts/demo/"; cp scripts/vault-lib.sh "$m/scripts/"
  sed 's/| base64 -d | sha256sum | cut -d. . -f1)" || secret_digest=missing/| base64 -d | sha256sum | cut -d" " -f1)"/' \
    scripts/demo/envs-status.sh > "$m/scripts/demo/envs-status.sh"
  grep -q 'secret_digest=missing' "$m/scripts/demo/envs-status.sh" && { echo "    mutation not applied"; return 1; }
  local out rc=0
  out="$(PATH="$TMP/fail-all/bin:$PATH" DEMO_SYNC_WAIT=1 timeout 60 bash "$m/scripts/demo/envs-status.sh" 2>&1 </dev/null)" || rc=$?
  if grep -q "RESULT:" <<<"$out"; then echo "    not detected: the unguarded lookup still reached the summary"; return 1; fi
}
try "status demos (envs-status, db-secrets, vault-status, db-status, image-updater-status) reach RESULT: FAIL when every lookup fails" \
  demos_survive_failures
try "self-test: envs-status.sh with the old unguarded Secret lookup stops before its summary (the 5d bug)" demos_mutation

# --- 12. Password rotation demo (Group 5, step 5f) ----------------------------------------
section "12. Password rotation: scripts/demo/secret-rotation.sh (local throw-away Vault, fake cluster)"
# The demo runs against a real Vault (the pinned CLI binary in dev mode:
# in memory, 127.0.0.1 only, kv v2 at secret/) and a fake kubectl that keeps
# a small cluster state in files and behaves like the real chain:
#   annotate externalsecret  -> "ESO" reads Vault, writes the Secret, new
#                               resourceVersion; in namespace database also
#                               "CloudNativePG": the role's password and
#                               passwordStatus.resourceVersion
#   exec ... backend         -> the password FILE follows its Secret only on
#                               the 3rd read after a change ("kubelet" delay)
#   exec -i ... postgres     -> psql login: the password from stdin must equal
#                               the role's password, else "password
#                               authentication failed"
# Both fakes write every command line they get to argv.log. Checks:
#   - prod without --yes and an unknown argument are refused before any
#     kubectl or vault command runs (argv.log stays empty)
#   - staging: RESULT PASS; Vault has a new 48-character password; the
#     other environments are unchanged; the old password was refused
#   - prod --yes: accepted and rotated
#   - no password or token in the output or on any command line; the new
#     password reached Vault through "password=-" (stdin)
ROT_DIR="$TMP/rotation"
ROT_PORT=18296
ROT_PID=""
ROT_TOKEN="validate-root-$RANDOM$RANDOM"

rotation_up() {
  local real_vault i e ns name ns_name
  real_vault="$(command -v vault)"
  rm -rf "$ROT_DIR"; mkdir -p "$ROT_DIR/bin" "$ROT_DIR/state"
  cat > "$ROT_DIR/bin/vault" <<EOF
#!/usr/bin/env bash
# vault wrapper (validate.sh): log the command line, then run the real CLI
printf 'vault %s\n' "\$*" >> "\$FAKE_STATE/argv.log"
exec "$real_vault" "\$@"
EOF
  cat > "$ROT_DIR/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# fake kubectl (validate.sh): a tiny cluster for secret-rotation.sh, state in $FAKE_STATE
S="$FAKE_STATE"
printf 'kubectl %s\n' "$*" >> "$S/argv.log"
env_of() { echo "${1##*-}"; }               # galaxy-db-role-app-staging / gitops-galaxy-db-staging -> staging
eso_sync() {                                # $1 namespace, $2 ExternalSecret = Secret name
  local e rv
  e="$(env_of "$2")"
  "$REAL_VAULT" kv get -format=json -mount=secret "gitops-galaxy/$e/database" | jq -j '.data.data.password' > "$S/secret.$1.$2"
  rv=$(( $(cat "$S/rv.$1.$2") + 100 )); echo "$rv" > "$S/rv.$1.$2"
  echo "2026-12-17T10:00:0$(( rv % 10 ))Z" > "$S/es.$1.$2"
  if [[ "$1" == database ]]; then           # the operator: ALTER ROLE from the new Secret
    cp "$S/secret.$1.$2" "$S/role.app_$e"; echo "$rv" > "$S/cnpg.app_$e"
  fi
}
case "$*" in
  "get pod vault-0 -n vault") exit 0 ;;
  port-forward*) exec sleep 600 ;;          # Vault already listens on the port
  "get cluster galaxy-db -n database -o jsonpath={.status.currentPrimary}") printf 'galaxy-db-1' ;;
  "get cluster galaxy-db -n database -o json")
    jq -n --arg d "$(cat "$S/cnpg.app_dev")" --arg s "$(cat "$S/cnpg.app_staging")" --arg p "$(cat "$S/cnpg.app_prod")" \
      '{status: {managedRolesStatus: {passwordStatus: {app_dev: {resourceVersion: $d}, app_staging: {resourceVersion: $s}, app_prod: {resourceVersion: $p}}}}}' ;;
  "get pods -n app-"*" -l app.kubernetes.io/component=backend -o jsonpath="*) printf 'gitops-galaxy-backend-%s-x1\n' "$(env_of "$4")" ;;
  "get pods -n "*" -o json")
    jq -n --arg ns "$4" '{items: [{metadata: {name: ("pod-" + $ns), uid: ("uid-" + $ns)}, status: {containerStatuses: [{restartCount: 0}]}}]}' ;;
  "get secret "*)
    case "$7" in
      *password*) base64 -w0 < "$S/secret.$5.$3" ;;
      *resourceVersion*) cat "$S/rv.$5.$3" ;;
      *) exit 99 ;;
    esac ;;
  "get externalsecret "*)
    case "$7" in
      *refreshTime*) cat "$S/es.$5.$3" ;;
      *refreshInterval*) printf '1m' ;;
      *) exit 99 ;;
    esac ;;
  "annotate externalsecret "*" --overwrite") eso_sync "$5" "$3" ;;
  "exec -n app-"*" -c backend -- python -c "*)
    e="$(env_of "$3")"; app="$S/secret.$3.gitops-galaxy-db-$e"; f="$S/file.$e"
    if ! cmp -s "$app" "$f"; then
      n=$(( $(cat "$S/lag.$e" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/lag.$e"
      if (( n >= 3 )); then cp "$app" "$f"; rm -f "$S/lag.$e"; fi
    fi
    sha256sum < "$f" | cut -d' ' -f1 ;;
  "exec -i -n database galaxy-db-1 -c postgres -- bash -c "*)
    role="${!#}"; IFS= read -r pw || true
    if [[ "$pw" == "$(cat "$S/role.$role")" ]]; then echo "$role@$role"
    else echo "psql: error: connection to server at \"127.0.0.1\", port 5432 failed: FATAL:  password authentication failed for user \"$role\""; exit 2; fi ;;
  *) echo "fake kubectl: unexpected: $*" >&2; exit 99 ;;
esac
EOF
  chmod +x "$ROT_DIR/bin/vault" "$ROT_DIR/bin/kubectl"
  vault server -dev -dev-root-token-id="$ROT_TOKEN" -dev-listen-address="127.0.0.1:$ROT_PORT" > "$ROT_DIR/server.log" 2>&1 &
  ROT_PID=$!
  for ((i = 0; i < 40; i++)); do
    curl -s -o /dev/null -m 1 "http://127.0.0.1:$ROT_PORT/v1/sys/health" && break
    sleep 0.25
  done
  printf '{"root_token": "%s"}\n' "$ROT_TOKEN" > "$ROT_DIR/vault-init.json"
  # Seed: every environment consistent (Vault = both Secrets = role = file).
  for e in dev staging prod; do
    printf 'old-%s-pw-%s' "$e" "$RANDOM" > "$ROT_DIR/state/seed"
    VAULT_ADDR="http://127.0.0.1:$ROT_PORT" VAULT_TOKEN="$ROT_TOKEN" "$real_vault" kv put -mount=secret "gitops-galaxy/$e/database" \
      username="app_$e" dbname="app_$e" host=galaxy-db-rw.database.svc port=5432 password=- < "$ROT_DIR/state/seed" >/dev/null || return 1
    for ns_name in "database galaxy-db-role-app-$e" "app-$e gitops-galaxy-db-$e"; do
      read -r ns name <<<"$ns_name"
      cp "$ROT_DIR/state/seed" "$ROT_DIR/state/secret.$ns.$name"
      echo 1000 > "$ROT_DIR/state/rv.$ns.$name"
      echo "2026-12-17T09:00:00Z" > "$ROT_DIR/state/es.$ns.$name"
    done
    cp "$ROT_DIR/state/seed" "$ROT_DIR/state/role.app_$e"; echo 1000 > "$ROT_DIR/state/cnpg.app_$e"
    cp "$ROT_DIR/state/seed" "$ROT_DIR/state/file.$e"
  done
  rm -f "$ROT_DIR/state/seed"
}
rotation_down() { [[ -n "$ROT_PID" ]] && { kill "$ROT_PID" 2>/dev/null; wait "$ROT_PID" 2>/dev/null; }; ROT_PID=""; }

# rot_pw <env>: the password in the test Vault (test helper only).
rot_pw() {
  VAULT_ADDR="http://127.0.0.1:$ROT_PORT" VAULT_TOKEN="$ROT_TOKEN" vault kv get -format=json -mount=secret \
    "gitops-galaxy/$1/database" | jq -j '.data.data.password'
}
# rot_run <script> <args...>: run the demo with the fakes; output in $ROT_DIR/out.log, rc in ROT_RC.
rot_run() {
  local script="$1"; shift
  : > "$ROT_DIR/state/argv.log"
  ROT_RC=0
  env -u VAULT_TOKEN -u VAULT_ADDR PATH="$ROT_DIR/bin:$PATH" FAKE_STATE="$ROT_DIR/state" REAL_VAULT="$(command -v vault)" \
    VAULT_LOCAL_PORT=$ROT_PORT VAULT_INIT_FILE="$ROT_DIR/vault-init.json" ROTATION_POLL_SECONDS=0.2 ROTATION_TIMEOUT=20 \
    timeout 90 bash "$script" "$@" > "$ROT_DIR/out.log" 2>&1 </dev/null || ROT_RC=$?
}
# rot_rotates <script> <env> [args]: one full rotation must PASS and leak nothing.
rot_rotates() {
  local script="$1" env="$2" e old new others_before others_after
  shift 2
  old="$(rot_pw "$env")"
  others_before="$(for e in dev staging prod; do [[ "$e" == "$env" ]] || rot_pw "$e"; echo; done)"
  rot_run "$script" "$env" "$@"
  new="$(rot_pw "$env")"
  others_after="$(for e in dev staging prod; do [[ "$e" == "$env" ]] || rot_pw "$e"; echo; done)"
  if [[ "$ROT_RC" -ne 0 ]] || ! grep -q '^RESULT: PASS' "$ROT_DIR/out.log"; then
    grep -E '^FAIL|REFUSED|ERROR' "$ROT_DIR/out.log" | head -5 | sed 's/^/    /'; echo "    $env: exit $ROT_RC, expected RESULT: PASS"; return 1
  fi
  [[ "${#new}" -eq 48 && "$new" != "$old" ]] || { echo "    $env: Vault has no new 48-character password"; return 1; }
  [[ "$others_after" == "$others_before" ]] || { echo "    $env: another environment's password changed"; return 1; }
  grep -q 'password authentication failed' "$ROT_DIR/out.log" || { echo "    $env: the old password was not shown as refused"; return 1; }
  grep -q "^vault kv patch -mount=secret gitops-galaxy/$env/database password=-$" "$ROT_DIR/state/argv.log" \
    || { echo "    $env: the new password did not go to Vault through stdin (password=-)"; return 1; }
  if grep -qF -e "$old" -e "$new" -e "$ROT_TOKEN" "$ROT_DIR/out.log" "$ROT_DIR/state/argv.log"; then
    echo "    $env: a password or the root token appears in the output or on a command line"; return 1
  fi
}

rotation_demo_cases() {
  rotation_up || { rotation_down; echo "    local Vault did not start"; return 1; }
  local rc=0
  rot_run scripts/demo/secret-rotation.sh prod
  if [[ "$ROT_RC" -ne 1 ]] || ! grep -q '^REFUSED' "$ROT_DIR/out.log" || [[ -s "$ROT_DIR/state/argv.log" ]]; then
    echo "    prod without --yes: exit $ROT_RC, must be refused before any kubectl/vault command"; rc=1
  fi
  rot_run scripts/demo/secret-rotation.sh staging --bogus
  if [[ "$ROT_RC" -ne 1 ]] || ! grep -q '^usage:' "$ROT_DIR/out.log" || [[ -s "$ROT_DIR/state/argv.log" ]]; then
    echo "    unknown argument: exit $ROT_RC, must print usage before any kubectl/vault command"; rc=1
  fi
  rot_rotates scripts/demo/secret-rotation.sh staging || rc=1
  rot_rotates scripts/demo/secret-rotation.sh prod --yes || rc=1
  rotation_down
  return "$rc"
}
# Self-test: a copy that puts the new password on the vault command line
# (password="$(openssl ...)" instead of the pipe into password=-) must FAIL.
rotation_mutation() {
  local m="$TMP/rotation-mut" rc=0
  mkdir -p "$m/scripts/demo"
  cp scripts/demo/lib.sh "$m/scripts/demo/"; cp scripts/vault-lib.sh "$m/scripts/"
  # shellcheck disable=SC2016  # the $ signs are the demo's own code, not to expand here
  sed 's/^if ! openssl rand -hex 24 | tr -d .\\n. | vault kv patch -mount=secret "$VAULT_PATH" password=- >/if ! vault kv patch -mount=secret "$VAULT_PATH" password="$(openssl rand -hex 24)" >/' \
    scripts/demo/secret-rotation.sh > "$m/scripts/demo/secret-rotation.sh"
  # shellcheck disable=SC2016  # literal text to find
  grep -q 'password="$(openssl rand -hex 24)"' "$m/scripts/demo/secret-rotation.sh" || { echo "    mutation not applied"; return 1; }
  rotation_up || { rotation_down; echo "    local Vault did not start"; return 1; }
  if rot_rotates "$m/scripts/demo/secret-rotation.sh" staging >/dev/null; then
    echo "    not detected: the password on the command line passed the test"; rc=1
  fi
  rotation_down
  return "$rc"
}
if command -v vault >/dev/null; then
  try "secret-rotation.sh: prod refused without --yes; staging + prod --yes rotate (Vault -> Secrets -> role -> pod file), old password refused, other environments unchanged, nothing leaked, stdin only" \
    rotation_demo_cases
  try "self-test: that check FAILS for a copy that puts the new password on the vault command line" rotation_mutation
else
  skip "secret-rotation.sh checks: vault CLI not installed (bash scripts/install-tools.sh)"
fi

# --- 13. Paths named in the README and the review runbook (Group 6) ----------------------------
section "13. Documentation: every path and script named in README.md and docs/review-runbook.md exists"
# doc_paths_exist <file>...: every repository path in the text (argocd/...,
# charts/..., ci/..., database/..., docs/..., external-secrets/..., infra/...,
# manifests/..., scripts/..., security/..., vault/..., app/...; globs such as
# argocd/apps/app-*.yaml allowed) must match a file or folder that a clone
# of the repository has, and every bare script name (xyz.sh) must be a file
# in the repository. A gitignored path counts as MISSING even if it exists on
# this laptop (e.g. docs/task/): a reviewer who clones the repository does
# not have it. Exceptions: LOCAL_ONLY, the files the documents name on
# purpose as files the reader creates. Skipped: a path that runs into a
# placeholder ("values-<env>.yaml").
doc_paths_exist() {
  python3 - "$@" <<'PY2'
import glob, os, re, subprocess, sys
TOP = r"(?:argocd|charts|ci|database|docs|external-secrets|infra|manifests|scripts|security|vault|app)/"
path_re = re.compile(r"(?<![\w./~-])(" + TOP + r"[\w./*-]*)")
sh_re = re.compile(r"(?<![\w./~*-])([\w-]+\.sh)\b")
tracked = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
script_names = {os.path.basename(f) for f in tracked if f.endswith(".sh")}
LOCAL_ONLY = {"security/secrets/secrets.env", "security/secrets/vault-init.json"}
def ignored(path):
    return subprocess.run(["git", "check-ignore", "-q", path]).returncode == 0
bad = []
checked = 0
for doc in sys.argv[1:]:
    text = open(doc).read()
    for m in path_re.finditer(text):
        path = m.group(1).rstrip(".,:")
        if text[m.end():m.end() + 1] == "<" or path in LOCAL_ONLY:
            continue
        checked += 1
        if not glob.glob(path):
            bad.append(f"{doc}: {path}")
        elif ignored(path):
            bad.append(f"{doc}: {path} (gitignored - not in a clone)")
    for m in sh_re.finditer(text):
        checked += 1
        if m.group(1) not in script_names:
            bad.append(f"{doc}: script {m.group(1)}")
for b in sorted(set(bad)):
    print(f"    missing: {b}")
print(f"    {checked} references checked")
sys.exit(1 if bad else 0)
PY2
}
# Self-test: a copy of the README that names a script that does not exist, a
# values file that does not exist and a gitignored file (docs/task/: on this
# laptop it exists but is ignored; in a clone it is missing) must FAIL and name all three.
doc_paths_mutation() {
  local m="$TMP/README-mut.md" p
  # shellcheck disable=SC2016  # literal Markdown text, nothing to expand
  { cat README.md
    echo 'Run `bash scripts/demo/no-such-demo.sh` and see charts/gitops-galaxy/values-qa.yaml.'
    echo 'The criteria are in docs/task/review-criteria.md.'; } > "$m"
  if doc_paths_exist "$m" > "$TMP/doc-mut.log" 2>&1; then
    echo "    not detected: the missing/gitignored paths passed the check"; return 1
  fi
  for p in no-such-demo.sh values-qa.yaml docs/task/review-criteria.md; do
    grep -q "$p" "$TMP/doc-mut.log" || { echo "    the check did not name $p"; return 1; }
  done
}
try "README.md and docs/review-runbook.md name only paths and scripts that exist" doc_paths_exist README.md docs/review-runbook.md
try "self-test: that check FAILS for a copy that names a missing script, a missing values file and a gitignored file" doc_paths_mutation

section "Summary"
printf '  %s\n' "${RESULTS[@]}"
if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; exit 1; fi
