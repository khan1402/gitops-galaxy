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
#      cluster): render + kubeconform
#   5. AppProject fences: every object an Application would deploy is allowed
#      by its AppProject (kind + namespace), as ArgoCD would check it
#   6. ArgoCD RBAC: the rendered policy passes "argocd admin settings rbac
#      validate" and every allowed/denied case of scripts/demo/argocd-rbac.sh
# Needs network access to download schemas and the pinned charts (read only).
# Tools: scripts/install-tools.sh (kubectl, helm v4, argocd, kubeconform);
# python3 with PyYAML; yamllint and shellcheck (those two are skipped if missing).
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
    manifests database/test-job.yaml argocd/install/namespace.yaml \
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
{ echo "---"; cat database/test-job.yaml; } >> "$TMP/cnpg-cluster.yaml"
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

# --- Live (optional) ---------------------------------------------------------------------
if [[ "${1:-}" == "--live" ]]; then
  section "Live, read-only (kubectl/argocd connected to the cluster)"
  for demo in argocd-status.sh argocd-rbac.sh db-status.sh image-updater-status.sh; do
    try "scripts/demo/$demo" bash "scripts/demo/$demo"
  done
fi

section "Summary"
printf '  %s\n' "${RESULTS[@]}"
if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; exit 1; fi
