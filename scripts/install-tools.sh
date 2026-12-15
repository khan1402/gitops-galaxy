#!/usr/bin/env bash
# install-tools.sh - install the pinned command-line tools for this project.
#
# Runs on the WSL laptop as your normal user (no sudo):
#   bash scripts/install-tools.sh
#
# Installs into ~/.local/bin:
#   kubectl      - talks to the Kubernetes API (same minor version as the cluster)
#   helm         - installs ArgoCD (bootstrap) and runs the Helm demos
#   argocd       - ArgoCD CLI (same version as the ArgoCD server)
#   kubeconform  - offline check of rendered manifests against the K8s schemas
#   crane        - copies/changes container images directly in the registry
#                  (no Docker needed): the Image Updater demos push test
#                  versions with it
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

# --- PATH check -----------------------------------------------------------------------------
# The shell runs the FIRST matching file on PATH. An older copy in
# /usr/local/bin would win over ~/.local/bin if it comes earlier.
echo
echo "==> Which copy the shell runs:"
path_ok=true
for tool in kubectl helm argocd kubeconform crane; do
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
