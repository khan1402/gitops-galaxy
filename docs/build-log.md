# Build log - gitops-galaxy

Working notes per build group: what was built, the decisions, and the gotchas,
in the format **Did / Problem / Fix**. The final README is written from this
file at the end of the project.

---

## Group 0 - Adapt the copied repo + platform base

### Did
- Renamed every Project 5 name: labels `app.kubernetes.io/part-of: gitops-galaxy`,
  images `zeek14/galaxy-backend` / `zeek14/galaxy-frontend`, Jenkins job
  `gitops-galaxy` and repo URL `https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git`
  (manifests/cicd/jenkins-casc.yaml), Slack footer, PV label
  `storage.gitops-galaxy/for`.
- Jenkinsfile and ci/build-agent-pod.yaml: names only (`IMAGE_PREFIX = 'galaxy'`,
  ServiceAccount `jenkins-agent`). Both are rewritten in Prompt 2.
- App: visible title is now "gitops galaxy 🌌" and outdated comments were
  updated (Ansible, Kibana, Filebeat, Grafana). No code changes.
- infra/proxmox/create-vm.sh: comments only (VM 600, why 128 GB, no Elasticsearch).
- scripts/setup-cluster.sh: removed the Elasticsearch / Fluent Bit kernel
  settings step (now 6 steps), SSH alias `galaxy-vm` in the header. Nothing
  else changes compared to what already ran.
- scripts/install-tools.sh (WSL laptop): pinned kubectl v1.37.4, Helm v4.3.3,
  argocd v3.6.6, kubeconform v0.8.0 into ~/.local/bin, every download
  checked against the published SHA-256 checksum, and a PATH check at the end.
- manifests/namespaces/: database, cicd, app-dev, app-staging, app-prod,
  helm-demo (+ Pod Security labels), and quotas.yaml with a ResourceQuota and a
  LimitRange per namespace. The sizing is explained in the file.
- manifests/storage/: only the Jenkins PV and the "manual" StorageClass remain.
- manifests/ingress/: Jenkins + ArgoCD. Grafana, Prometheus, Alertmanager,
  Kibana and the app Ingress were removed (the app Ingress moves into the chart).
- manifests/cicd/rbac.yaml: the Role that let build pods patch Deployments is
  gone. Only the Jenkins controller has rights (build pods in "cicd").
- Secrets: Grafana/Alertmanager removed. Added the ArgoCD repository Secret
  `argocd/repo-gitops-galaxy` (label `argocd.argoproj.io/secret-type: repository`)
  with a separate, read-only Gitea token.
- Pinned the Jenkins image to `jenkins/jenkins:2.580.3-lts-jdk21` and busybox
  to `1.38.0` (before: moving tags `lts-jdk21` and `1.36`).
- .gitignore: still protects secrets.env and Python caches. Added
  `security/secrets/*.env`, pytest/ruff caches, `.venv/`, Helm `*.tgz` and
  `charts/*/charts/`.
- .yamllint.yaml: yamllint rules for Kubernetes YAML (Helm templates excluded;
  they are checked with helm lint / helm template).

### Decisions
- **Network policies deleted** (security/network-policies/). Minikube's
  default CNI with the Docker driver does not enforce NetworkPolicy objects.
  Policies that exist but have no effect would be misleading in a review.
- **ArgoCD manages the platform manifests** through two extra child
  Applications (Group 2): `cluster-base` (namespaces, quotas, storage, ingress)
  and `jenkins` (manifests/cicd/). deploy-all.sh applies namespaces and quotas
  once with kubectl before ArgoCD exists; ArgoCD then adopts them.
- **Safety annotations** `argocd.argoproj.io/sync-options: Prune=false,Delete=false`
  on every namespace, the Jenkins PV, the "manual" StorageClass and the
  Jenkins PVC. Pruning or deleting an Application can never delete a
  namespace (and everything in it) or the Jenkins data. The PVC was added
  because a deleted claim leaves its Retain PV in state "Released", and that
  PV cannot be bound again without manual cleanup.
- **The "argocd" namespace is not managed by ArgoCD.** install-argocd.sh
  creates it, together with its own ResourceQuota/LimitRange (Group 2).
  ArgoCD must never manage the namespace it runs in.
- **Secrets stay outside Git and ArgoCD.** ArgoCD prunes only resources that
  carry its tracking annotation. Secrets created by create-secrets.sh do not
  carry it, so no Application deletes or changes them.
- **Build pods have no Kubernetes API rights** (ServiceAccount `jenkins-agent`,
  `automountServiceAccountToken: false`). In this project the pipeline
  changes Git and talks to ArgoCD with a scoped ArgoCD token (Prompt 2).
- **Database storage = dynamic provisioning** on the default class "standard".
  The CNPG operator creates and names its own PVCs, so a hand-made PV would
  have to match names chosen by the operator.
- **Quota sizing**: CPU requests are the tight compute resource (the quotas
  add up to 11.5 of 14 CPU). Memory request quotas add up to under 20 GiB of
  124 GiB. Only "database" may create PVCs (max 2Gi each); app namespaces
  allow 0 PVCs, 0 NodePorts and 0 LoadBalancers.
- **Helm 4** (v4.3.3) is pinned on the laptop because it is the current stable
  major version. Helm 3 still gets patch releases (v3.22.x).
- **Pod Security**: database, app-* and helm-demo use `restricted`; cicd uses
  `baseline` (Kaniko needs root) with a `restricted` warning, as in Project 5.

### Problem / Fix
- **Problem:** on first boot, setup-cluster.sh failed with an apt lock error,
  because cloud-init was still running apt on the new VM.
  **Fix:** wait for cloud-init first: `ssh galaxy-vm 'cloud-init status --wait'`,
  then run setup-cluster.sh (now also in the script header).
- **Problem:** after setup the VM reported a pending kernel upgrade.
  **Fix:** reboot the VM once after setup-cluster.sh. Minikube starts again
  through the `minikube.service` systemd unit.
- **Problem:** on the laptop `~/.local/bin` is not on PATH, and older copies
  (kubectl v1.37.2, Helm v3.22.1) in /usr/local/bin would be used instead
  of the pinned tools.
  **Fix:** install-tools.sh prints which copy the shell runs. Put
  `~/.local/bin` first on PATH in ~/.bashrc.
- **Problem:** the VM still has the old kernel-settings file
  `/etc/sysctl.d/90-cluster-chronicles.conf`, and the systemd unit
  description still says "cluster-chronicles". Removing the step from the
  script does not undo what already ran.
  **Fix:** harmless, but removable on galaxy-vm:
  `sudo rm /etc/sysctl.d/90-cluster-chronicles.conf`. The unit description
  only changes if setup-cluster.sh is run again.

- **Problem:** shellcheck SC2337 in ci/notify.sh and install-tools.sh:
  `cmd | grep -q` under `pipefail` can report failure even on a match.
  `grep -q` stops reading early, and the first command then dies with SIGPIPE.
  **Fix:** store the output first (`code="$(curl ...)"`, `grep -q <<<"$(...)"`)
  and test that.
- **Problem:** several copied files had no newline at the end (yamllint error).
  **Fix:** added the final newline; no content changed.

### Open points for later prompts
- Prompt 2: build-agent-pod.yaml still uses moving tags (`kaniko:debug`,
  `trivy:latest`, `k6:latest`), and Jenkins plugins are not version-pinned.
  The Jenkinsfile still deploys with kubectl to namespace "app".
- Prompt 2: the Jenkins Gitea token (GITEA_TOKEN) is read-only; a pipeline
  that commits to Git needs write scope.

---

## Live-test checklist

Run in order. Mark each line when it has passed on the live cluster.

### Group 0
- [ ] WSL: `bash scripts/install-tools.sh` → all four tools installed, PATH check all `OK`
- [ ] WSL: `kubectl version` → client v1.37.4, server v1.37.x
- [ ] WSL: namespaces + quotas applied, `kubectl get ns -l app.kubernetes.io/part-of=gitops-galaxy` lists 6 namespaces
- [ ] WSL: `kubectl describe quota,limitrange -n app-dev` shows the numbers from quotas.yaml
- [ ] WSL: a root pod is rejected in app-dev (Pod Security `restricted`)
- [ ] WSL: storage applied, `kubectl get pv jenkins-home` → STATUS Available
- [ ] WSL: `bash scripts/create-secrets.sh` → cicd Secrets created, argocd skipped (namespace comes in Group 2)
