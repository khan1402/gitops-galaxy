# gitops-galaxy - rules for Claude Code

## What this project is
School DevOps Project 6 "GitOps Galaxy" (kood/sisu).
- Task brief: docs/task/project-description.md
- Review criteria: docs/task/review-criteria.md
Every check in review-criteria.md must be demonstrable on the live cluster.

The repo starts from files copied from Project 5 (cluster-chronicles): app/, ci/,
manifests/, scripts/, security/, infra/, charts/gitops-galaxy/templates/ and the
Jenkinsfile. They must be adapted. Nothing may reference the cluster-chronicles
repo, its names, or depend on it. This repo is fully self-contained.

## Fixed design decisions (do not change without asking me)
- Cluster: ALREADY BUILT AND RUNNING. Proxmox VM 600 "gitops-galaxy"
  (16 vCPU, 128 GB RAM, 40 GB disk), created with infra/proxmox/create-vm.sh,
  set up with scripts/setup-cluster.sh. Single-node Minikube (Docker driver,
  Kubernetes v1.37) with the addons ingress, metrics-server, storage-provisioner
  and default-storageclass. Minikube starts automatically on VM boot.
- DISK is the tight resource: keep every PVC small, keep the whole project
  under ~30 GB on disk.
- VM IP 192.168.0.122, defined in ONE place per script. SSH alias from my
  laptop: "galaxy-vm" (user devops). nginx "stream" on the VM forwards ports
  80/443/8443 to the Minikube node. Web UIs are reached through Ingress at
  <tool>.192.168.0.122.nip.io. kubectl runs on my laptop (WSL) against
  https://192.168.0.122:8443.
- App: Python FastAPI backend (port 3000) + FastAPI/Jinja2 frontend from app/.
  Keep the app unchanged except image names. The app does NOT use the database.
- Images: public Docker Hub repos zeek14/galaxy-backend and zeek14/galaxy-frontend.
  Tags are strict semver X.Y.Z. Backend and frontend always share one version.
- Git: Gitea https://gitea.kood.tech/zeeshankhan/gitops-galaxy is the source of
  truth for ArgoCD. GitHub is only a mirror I push to by hand. One repo holds the
  app code, the Helm chart and all GitOps config.
- ArgoCD is installed with Helm (bootstrap). Everything else in the cluster is
  managed by ArgoCD Applications (app-of-apps pattern). Exception: the "helm-demo"
  namespace, used only for the manual Helm rollback demo.
- Database: CloudNativePG (operator chart + cluster chart from the official
  cloudnative-pg Helm repo), namespace "database", 1 instance, 2Gi PVC on
  Minikube's default StorageClass "standard", one database per environment.
  Do NOT use Bitnami charts or images (deprecated, no longer updated since 2025).
- Namespaces: argocd, database, cicd, app-dev, app-staging, app-prod, helm-demo
  (later also vault, external-secrets). Every namespace that runs workloads gets
  a ResourceQuota and a LimitRange. Keep Pod Security labels as in Project 5.
- Secrets: never in Git. Created from security/secrets/secrets.env (gitignored)
  by scripts/create-secrets.sh. Later: HashiCorp Vault + External Secrets Operator.
- CI: Jenkins in the cluster (namespace cicd), Kaniko builds, Trivy scans (kept
  from Project 5). Jenkins never deploys with kubectl. It changes Git and talks to
  ArgoCD with the argocd CLI using a scoped token.
- Fast demos: ArgoCD reconciliation around 30 s, Image Updater interval around
  30 s, readiness probes + short progressDeadlineSeconds, so a broken version
  shows as failed within about 60 s.
- Pin every chart and image version. Check the CURRENT stable versions on Artifact
  Hub / official docs before pinning; do not rely on memory. ArgoCD Image Updater
  v1.x is configured with the ImageUpdater CRD, not Application annotations.

## Working rules
- A live cluster exists, but you NEVER touch it: never run kubectl, helm
  install/upgrade/rollback/test, minikube, argocd login, ssh, scp, or anything
  that touches Proxmox, the VM or any network service of mine. I run every live
  command myself. Validate offline only: helm lint, helm template, kubeconform
  -strict (with CRD schemas where available), yamllint, shellcheck, bash -n,
  ruff, pytest. Install missing CLI tools into ~/.local/bin without sudo.
- When something must be checked on the live cluster, give me the exact
  commands, say where to run them (WSL laptop / galaxy-vm / Proxmox Shell),
  and wait for my output.
- NEVER git push. NEVER git commit. I commit myself.
- File style as in Project 5: every file starts with a header comment (what it
  is, where it runs, how to run it). Comments explain WHY, in simple English for
  a DevOps beginner. Consistent formatting. Helm naming conventions.
- Bash scripts: set -euo pipefail, idempotent, and the header says exactly where
  the script runs (WSL laptop / galaxy-vm / Proxmox host / Jenkins pod).
- Every review check gets a demo script in scripts/demo/ that finishes in 60 s
  or less, never rebuilds the VM or the cluster, and prints clear PASS/FAIL output.
- Do NOT write README.md or final docs (done at the very end). Instead, keep
  docs/build-log.md: per group, what was built, the decisions and the gotchas,
  in the format Did / Problem / Fix.
- When explaining, use simple words and proper technical terms, phrase it
  impersonally ("in this project ..."), and use no analogies or imaginary examples.
- Keep scope tight: no features beyond the task brief unless I ask.

## End of every group: stop and report
1. Files created/changed.
2. Key decisions and why (short points).
3. Offline validation results.
4. The live commands I should run now to test this group (where to run each),
   and keep a running "Live-test checklist" in docs/build-log.md.
5. The commit commands for me:
   git add .
   git commit -m "<message>"
   git push origin main
   git push github main
Then WAIT for me to say "continue".