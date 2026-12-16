#!/usr/bin/env bash
# install-tools.sh - install the pinned command-line tools for this project.
#
# Runs on the WSL laptop as your normal user (no sudo):
#   bash scripts/install-tools.sh             the CLI tools below
#   bash scripts/install-tools.sh --groovy    + the offline Jenkinsfile syntax check
#
# Installs into ~/.local/bin:
#   kubectl      - talks to the Kubernetes API (same minor version as the cluster)
#   helm         - installs ArgoCD (bootstrap) and runs the Helm demos
#   argocd       - ArgoCD CLI (same version as the ArgoCD server)
#   kubeconform  - offline check of rendered manifests against the K8s schemas
#   crane        - copies/changes container images directly in the registry
#                  (no Docker needed): the Image Updater demos push test
#                  versions with it
#   vault        - HashiCorp Vault CLI (same version as the Vault server,
#                  vault/values.yaml): scripts/vault-init.sh, vault-unseal.sh
#                  and the Vault demos talk to Vault with it through
#                  "kubectl port-forward"; validate.sh checks the policy files
#                  with "vault policy fmt"
#   groovy-syntax  - (only with --groovy) checks the Jenkinsfile's Groovy syntax
#                  offline, used by scripts/validate.sh. Needs Java: a Temurin
#                  JRE 21 and the Groovy 4 jar go to ~/.local/share/groovy-check
#                  (about 60 MB). Jenkins' own linter checks the declarative
#                  structure live (scripts/demo/jenkins-status.sh).
#   groovy-run     - (only with --groovy) runs a Groovy script with the same
#                  JRE + jar: validate.sh runs the Jenkinsfile's loop guard
#                  rule with test cases
#
# Every download is checked against the SHA-256 checksum the project publishes,
# so a broken or changed download is never installed.
#
# Safe to run again: a tool whose pinned version is already in ~/.local/bin
# is skipped. To upgrade, change the version below and run the script again.
set -euo pipefail

# --- Pinned versions (checked on the official release pages, 2026-12-12) --------
KUBECTL_VERSION=v1.37.4       # the cluster runs Kubernetes 1.37
HELM_VERSION=v4.3.3           # Helm 4 = current stable major version
ARGOCD_VERSION=v3.6.6         # must match the ArgoCD server (argocd/install/values.yaml)
KUBECONFORM_VERSION=v0.8.0
CRANE_VERSION=v0.22.1         # go-containerregistry (latest release, 2026-09-04)
VAULT_VERSION=2.2.2           # must match the Vault server (vault/values.yaml); checked 2026-12-16
# --groovy only (checked 2026-12-15): Temurin JRE + Groovy jar from Maven Central
JRE_RELEASE=jdk-21.0.13.1+2
JRE_FILE=OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz
JRE_SHA256=18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0
GROOVY_VERSION=4.0.33
GROOVY_SHA512=ee9e9dff920e26d333121f21c6f01c11c72096f3610a206102c12b13319ee08aa3ee6e6451616b3c4731ea1560a03141daa4e0ba4fc96e5a529d3cdd78536067

BIN_DIR="$HOME/.local/bin"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$BIN_DIR"

# download <url> <file>: quiet, fails on HTTP errors, retries short network hiccups
download() { curl -fsSL --retry 3 -o "$2" "$1"; }

# verify <file> <expected-sha256>: stop the script if the checksum differs
verify() {
  echo "$2  $1" | sha256sum --check --quiet - \
    || { echo "ERROR: checksum mismatch for $1 - not installed"; exit 1; }
}

# installed <tool> <version>: true if ~/.local/bin/<tool> already reports <version>.
# Each tool prints its version differently, so the caller passes the command.
installed() {
  local tool="$1" version="$2"; shift 2
  # <<< instead of a pipe: "grep -q" stops reading early, which can make the
  # first command fail with SIGPIPE and, with pipefail, the whole check.
  [[ -x "$BIN_DIR/$tool" ]] && grep -q -- "$version" <<<"$("$BIN_DIR/$tool" "$@" 2>/dev/null)"
}

# --- kubectl -----------------------------------------------------------------------
if installed kubectl "$KUBECTL_VERSION" version --client; then
  echo "==> kubectl $KUBECTL_VERSION already installed - skipped"
else
  echo "==> kubectl $KUBECTL_VERSION"
  url="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
  download "$url" "$TMP/kubectl"
  download "$url.sha256" "$TMP/kubectl.sha256"
  verify "$TMP/kubectl" "$(cat "$TMP/kubectl.sha256")"
  install -m 0755 "$TMP/kubectl" "$BIN_DIR/kubectl"
fi

# --- helm ----------------------------------------------------------------------------
if installed helm "$HELM_VERSION" version --short; then
  echo "==> helm $HELM_VERSION already installed - skipped"
else
  echo "==> helm $HELM_VERSION"
  file="helm-${HELM_VERSION}-linux-amd64.tar.gz"
  download "https://get.helm.sh/$file" "$TMP/$file"
  download "https://get.helm.sh/$file.sha256sum" "$TMP/$file.sha256sum"
  verify "$TMP/$file" "$(cut -d' ' -f1 "$TMP/$file.sha256sum")"
  tar -xzf "$TMP/$file" -C "$TMP" linux-amd64/helm
  install -m 0755 "$TMP/linux-amd64/helm" "$BIN_DIR/helm"
fi

# --- argocd ----------------------------------------------------------------------------
if installed argocd "$ARGOCD_VERSION" version --client --short; then
  echo "==> argocd $ARGOCD_VERSION already installed - skipped"
else
  echo "==> argocd $ARGOCD_VERSION"
  base="https://github.com/argoproj/argo-cd/releases/download/${ARGOCD_VERSION}"
  download "$base/argocd-linux-amd64" "$TMP/argocd"
  download "$base/cli_checksums.txt" "$TMP/argocd.sums"
  verify "$TMP/argocd" "$(awk '$2 == "argocd-linux-amd64" {print $1}' "$TMP/argocd.sums")"
  install -m 0755 "$TMP/argocd" "$BIN_DIR/argocd"
fi

# --- kubeconform ------------------------------------------------------------------------
if installed kubeconform "${KUBECONFORM_VERSION#v}" -v; then
  echo "==> kubeconform $KUBECONFORM_VERSION already installed - skipped"
else
  echo "==> kubeconform $KUBECONFORM_VERSION"
  base="https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}"
  file="kubeconform-linux-amd64.tar.gz"
  download "$base/$file" "$TMP/$file"
  download "$base/CHECKSUMS" "$TMP/kubeconform.sums"
  verify "$TMP/$file" "$(awk -v f="$file" '$2 == f {print $1}' "$TMP/kubeconform.sums")"
  tar -xzf "$TMP/$file" -C "$TMP" kubeconform
  install -m 0755 "$TMP/kubeconform" "$BIN_DIR/kubeconform"
fi

# --- crane ------------------------------------------------------------------------------
if installed crane "${CRANE_VERSION#v}" version; then
  echo "==> crane $CRANE_VERSION already installed - skipped"
else
  echo "==> crane $CRANE_VERSION"
  base="https://github.com/google/go-containerregistry/releases/download/${CRANE_VERSION}"
  file="go-containerregistry_Linux_x86_64.tar.gz"
  download "$base/$file" "$TMP/$file"
  download "$base/checksums.txt" "$TMP/crane.sums"
  verify "$TMP/$file" "$(awk -v f="$file" '$2 == f {print $1}' "$TMP/crane.sums")"
  tar -xzf "$TMP/$file" -C "$TMP" crane
  install -m 0755 "$TMP/crane" "$BIN_DIR/crane"
fi

# --- vault ------------------------------------------------------------------------------
# Published as a zip. Unpacked with python3 (always present) instead of
# "unzip", which a fresh WSL Ubuntu does not have.
if installed vault "v$VAULT_VERSION" version; then
  echo "==> vault $VAULT_VERSION already installed - skipped"
else
  echo "==> vault $VAULT_VERSION"
  base="https://releases.hashicorp.com/vault/${VAULT_VERSION}"
  file="vault_${VAULT_VERSION}_linux_amd64.zip"
  download "$base/$file" "$TMP/$file"
  download "$base/vault_${VAULT_VERSION}_SHA256SUMS" "$TMP/vault.sums"
  verify "$TMP/$file" "$(awk -v f="$file" '$2 == f {print $1}' "$TMP/vault.sums")"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("vault", sys.argv[2])' "$TMP/$file" "$TMP"
  install -m 0755 "$TMP/vault" "$BIN_DIR/vault"
fi

# --- groovy-syntax (optional) ------------------------------------------------------------
if [[ "${1:-}" == "--groovy" ]]; then
  GDIR="$HOME/.local/share/groovy-check"
  jar="$GDIR/groovy-$GROOVY_VERSION.jar"
  mkdir -p "$GDIR"
  if [[ -x "$GDIR/$JRE_RELEASE-jre/bin/java" ]]; then
    echo "==> JRE $JRE_RELEASE already installed - skipped"
  else
    echo "==> JRE $JRE_RELEASE (Temurin)"
    download "https://github.com/adoptium/temurin21-binaries/releases/download/${JRE_RELEASE/+/%2B}/$JRE_FILE" "$TMP/jre.tar.gz"
    verify "$TMP/jre.tar.gz" "$JRE_SHA256"
    tar -xzf "$TMP/jre.tar.gz" -C "$GDIR"
  fi
  if [[ -f "$jar" ]] && echo "$GROOVY_SHA512  $jar" | sha512sum --check --quiet - 2>/dev/null; then
    echo "==> Groovy $GROOVY_VERSION already installed - skipped"
  else
    echo "==> Groovy $GROOVY_VERSION (jar)"
    download "https://repo1.maven.org/maven2/org/apache/groovy/groovy/$GROOVY_VERSION/groovy-$GROOVY_VERSION.jar" "$TMP/groovy.jar"
    echo "$GROOVY_SHA512  $TMP/groovy.jar" | sha512sum --check --quiet - \
      || { echo "ERROR: checksum mismatch for groovy.jar - not installed"; exit 1; }
    install -m 0644 "$TMP/groovy.jar" "$jar"
  fi
  # Parse only (phase CONVERSION): syntax errors fail; Jenkins step names,
  # which plain Groovy does not know, are not checked here.
  # shellcheck disable=SC2016  # ${args[0]} is Groovy code, not a shell variable
  printf '%s\n' \
    'import org.codehaus.groovy.control.CompilationUnit' \
    'import org.codehaus.groovy.control.Phases' \
    'def cu = new CompilationUnit()' \
    'cu.addSource(new File(args[0]))' \
    'cu.compile(Phases.CONVERSION)' \
    'println "Groovy syntax OK: ${args[0]}"' > "$GDIR/syntax.groovy"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    '# groovy-syntax <file> - Groovy syntax check (from scripts/install-tools.sh --groovy)' \
    "exec \"$GDIR/$JRE_RELEASE-jre/bin/java\" -cp \"$jar\" groovy.ui.GroovyMain \"$GDIR/syntax.groovy\" \"\$@\"" \
    > "$TMP/groovy-syntax"
  install -m 0755 "$TMP/groovy-syntax" "$BIN_DIR/groovy-syntax"
  echo "==> groovy-syntax installed: $BIN_DIR/groovy-syntax"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    '# groovy-run <script.groovy> [args] - run a Groovy script (from scripts/install-tools.sh --groovy)' \
    "exec \"$GDIR/$JRE_RELEASE-jre/bin/java\" -cp \"$jar\" groovy.ui.GroovyMain \"\$@\"" \
    > "$TMP/groovy-run"
  install -m 0755 "$TMP/groovy-run" "$BIN_DIR/groovy-run"
  echo "==> groovy-run installed: $BIN_DIR/groovy-run"
fi

# --- PATH check -----------------------------------------------------------------------------
# The shell runs the FIRST matching file on PATH. An older copy in
# /usr/local/bin would win over ~/.local/bin if it comes earlier.
echo
echo "==> Which copy the shell runs:"
path_ok=true
for tool in kubectl helm argocd kubeconform crane vault; do
  found="$(command -v "$tool" || echo "not on PATH")"
  if [[ "$found" == "$BIN_DIR/$tool" ]]; then
    echo "  OK    $tool -> $found"
  else
    echo "  WARN  $tool -> $found (expected $BIN_DIR/$tool)"
    path_ok=false
  fi
done

if [[ "$path_ok" != true ]]; then
  echo
  echo "Put ~/.local/bin FIRST on PATH, then open a new shell:"
  echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc"
fi
