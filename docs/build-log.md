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

## Group 1 - Helm: database chart + custom application chart

### Did
- **Database (existing charts, CloudNativePG)**, versions checked on
  https://cloudnative-pg.github.io/charts/index.yaml on 2026-12-12:
  - database/operator-values.yaml: chart `cloudnative-pg` 0.30.0 (operator
    1.31.0), namespace-scoped (`config.clusterWide: false`), small resources.
  - database/cluster-values.yaml: chart `cluster` 0.9.0, Cluster `galaxy-db`,
    1 instance, 2Gi PVC on "standard", PostgreSQL image pinned to
    `ghcr.io/cloudnative-pg/postgresql:18.7-202612070809-minimal-trixie`.
    One database per environment: `app_dev` (initdb, Secret `galaxy-db-app`
    generated by the operator), `app_staging` / `app_prod` (managed roles +
    CNPG `Database` objects, passwords in `galaxy-db-app-staging/-prod`).
  - database/test-job.yaml: psql Job (same image as the database) - connect,
    create table, insert, read back, `RESULT: PASS`. backoffLimit 2,
    activeDeadlineSeconds 120, ttlSecondsAfterFinished 600. ArgoCD PostSync hook.
  - scripts/create-secrets.sh: creates the staging/prod role password Secrets
    once, with random passwords (never overwritten, label `cnpg.io/reload`).
  - Demos: db-status.sh, db-test-job.sh, db-persistence.sh, plus
    scripts/demo/lib.sh (shared step / check / PASS-FAIL summary helpers).
- **Custom chart charts/gitops-galaxy** (chart 0.1.0, appVersion 1.0.0):
  Chart.yaml, values.yaml (every parameter documented), _helpers.tpl,
  NOTES.txt, 7 templates (2 Deployments, 2 Services, ConfigMap, HPA, Ingress),
  hook `hooks/release-check-job.yaml`, test `tests/test-health.yaml`,
  values-dev.yaml, ci/{image-version,resources,env}-values.yaml, .helmignore.
  The Project 5 security settings, probes and zero-downtime rolling update are
  kept; `progressDeadlineSeconds: 60` was added.
- **Helm demos** (namespace helm-demo, plain helm CLI): helm-values-demo.sh,
  helm-rollback.sh, helm-test.sh, base values scripts/demo/helm-demo-values.yaml.
- .shellcheckrc so shellcheck follows `source lib.sh` in the demo scripts.

### Decisions
- **Lifecycle hook = post-install,post-upgrade "release-check" Job.** A Ready
  pod only proves its own /health answers. The hook requests the real page
  "/" through the frontend Service. The frontend returns 200 only when its call
  to the backend worked, and the page must show "Frontend <tag>" and
  "Backend <tag>". So "deployed" means "users get a working page on the
  expected versions". A failure marks the Helm release failed, and under
  ArgoCD it marks the sync failed. Prompt 2 can use that failed sync to
  trigger a rollback.
- **Names**: release name `gitops-galaxy` everywhere, so the objects are
  `gitops-galaxy-backend` / `gitops-galaxy-frontend` (standard Helm fullname
  rule: the release name is used alone when it already contains the chart
  name). Selector labels: name + instance + component (no version - a
  Deployment selector is immutable). `app.kubernetes.io/version` = the
  component's image tag, not appVersion, because the Image Updater changes
  tags without touching Chart.yaml.
- **Frontend `replicas` is always rendered**, also with the HPA on. It is the
  starting size. ArgoCD ignores the live value that the HPA changes
  (ignoreDifferences on /spec/replicas, Group 2). This is the real reason for
  that ignoreDifferences entry.
- **ConfigMap checksum annotation** on the frontend pod template: a changed
  env value in the ConfigMap rolls out new pods automatically (otherwise pods
  keep the old environment until they restart).
- **Environment variables** in three forms: `environment` -> APP_ENVIRONMENT
  in both containers, `frontend.config` -> ConfigMap (envFrom), and
  `<component>.env` -> plain env. The app reads only BACKEND_URL; the others
  prove that values reach the running pod (`kubectl exec ... printenv`).
- **Image version demo uses 0.9.0** (an older build of the same code), not
  1.0.1. 1.0.1 is kept for the Image Updater demo (Prompt 2): if 1.0.1
  existed already, the Image Updater would pick it up immediately.
- **Broken version for the rollback demo** = the backend readiness probe asks
  for a path the app does not have (`--set backend.readinessProbe.httpGet.path=/broken-readiness`).
  The pod starts but never becomes Ready, which is how a broken version looks
  to Kubernetes. maxUnavailable 0 keeps the old pod serving the whole time.
- **Helper image** for the hook and the test: `busybox:1.38.0` (sh + wget),
  the same image as the Jenkins init container. It runs as UID 65534 under
  Pod Security "restricted".
- **Database operator namespace-scoped**: `clusterWide: false` makes it watch
  only "database" with a namespaced Role. Cluster-scoped objects it still
  needs (for the "platform" AppProject in Group 2): CustomResourceDefinition,
  ClusterRole, ClusterRoleBinding, MutatingWebhookConfiguration,
  ValidatingWebhookConfiguration.
- **No superuser Secret, no PDB** on the database (`enableSuperuserAccess: false`,
  `enablePDB: false`): nothing logs in as postgres over the network, and on
  one node a PDB would only block maintenance. Admin access = `kubectl exec`
  into the pod (local peer authentication).
- **No chart dependencies**: the app chart does not include the database as a
  sub-chart. The database has its own lifecycle (own ArgoCD Applications).
  Chart.yaml explains where dependencies would go (`dependencies:` in
  Chart.yaml for Helm 3+; requirements.yaml was Helm 2).

### How ArgoCD treats Helm hooks (checked, not guessed)
Sources: docs/user-guide/helm.md and the hook code in
`gitops-engine/pkg/sync/hook/` of argo-cd at tag v3.6.6.
- ArgoCD renders the chart with `helm template`. There is no Helm release,
  so `helm history`, `helm rollback` and `helm test` do not apply to
  ArgoCD-managed apps.
- `pre-install` and `pre-upgrade` -> PreSync. `post-install` and
  `post-upgrade` -> PostSync. ArgoCD cannot tell an install from an upgrade
  (every operation is a "sync"), so a hook with both annotations runs once,
  on every sync. `hook-weight` -> sync-wave. `hook-delete-policy` is supported
  (before-hook-creation, hook-succeeded, hook-failed).
- **`helm.sh/hook: test` is never run by ArgoCD.** In
  `pkg/sync/hook/helm/type.go` only pre/post-install and pre/post-upgrade map
  to a hook type. In `hook.go`, `IsHook()` is true for ANY `helm.sh/hook`
  value, so the test pod counts as a hook. But it has no hook type, so
  `syncPhases()` returns no phase and it is never applied. The same applies
  to the CNPG cluster chart's own test Job `galaxy-db-ping-test` (alpine,
  root, `apk add`), which would otherwise be rejected by Pod Security
  "restricted" in the database namespace.
- If a resource has an ArgoCD hook annotation, ArgoCD ignores its Helm hook
  annotations (that resource only).
- Hooks are created with `kubectl apply`, so a hook with a fixed name needs
  `before-hook-creation` to be re-run (used on both Jobs).
- ArgoCD v3.6.6 ships health checks for the CNPG `Cluster` and `Database`
  kinds (resource_customizations/postgresql.cnpg.io/), so the database's
  PostSync test Job starts only after the Cluster is "Cluster in healthy state".

### Problem / Fix
- **Problem:** Helm 4 is the pinned version, and some flags changed from
  Helm 3. `--wait` now takes a strategy (`watcher` when given alone; the
  default without the flag is `hookOnly`), `--atomic` is now
  `--rollback-on-failure`, `helm status` has no `--show-resources`, and new
  releases use server-side apply by default.
  **Fix:** checked every flag the demos use with `helm <cmd> --help` (v4.3.3)
  and the status/test output strings in the Helm source.
- **Problem:** the cluster chart rendered a monitoring ConfigMap even with
  monitoring off (`instrumentation.logicalReplication` defaults to true).
  **Fix:** set it to false; the render now has no unused ConfigMap.
- **Problem:** in a demo, `kubectl exec deployment/x` can land on an old pod
  that is still terminating right after a rollout, which shows old env values.
  **Fix:** helm-values-demo.sh picks the newest pod without a
  deletionTimestamp.
- **Problem:** under `set -e`, a bare `[[ ... ]]` that is false stops a demo
  before its FAIL line is printed.
  **Fix:** lib.sh `verify "<text>" <command>` records PASS/FAIL from the
  exit code without stopping the script.
- **Problem:** kubeconform cannot validate CRD-based objects offline without
  their schemas.
  **Fix:** validated `Cluster` / `Database` with the CRD schemas from the
  public datreeio CRDs-catalog (`-schema-location`). The
  CustomResourceDefinition objects themselves are skipped.

- **Problem (live test):** helm-rollback.sh built the broken revision with
  `-f helm-demo-values.yaml`. After helm-values-demo.sh (stable = 0.9.0) the
  broken revision also reset the version to 1.0.0 and dropped the demo
  env/resources. The frontend rolled to 1.0.0 during the "failure", and the
  "users still get the OLD version" line showed 1.0.0, which was misleading.
  **Fix:** the broken revision uses `--reuse-values --set backend.readinessProbe.httpGet.path=...`,
  so it is the stable revision plus ONE change. The script prints the
  manifest diff between the two revisions, and a check requires that every
  changed line is the probe path. The page and images during the failure
  are compared with the ones recorded at the stable revision.
- **Problem (live test):** the rollback demo listed Unhealthy events of older
  pods too.
  **Fix:** it now shows only the events of the new broken pod
  (`--field-selector involvedObject.name=<pod>,reason=Unhealthy`) and
  checks that this pod was never Ready.
- **Problem (live test):** helm-values-demo.sh took exactly 60 s on the
  second run: two full rollouts, frontend pods replaced one after the other,
  readiness checked every 5 s, and every live value read twice.
  **Fix:** the reset step is skipped when the live objects already show the
  base values. In helm-demo only (helm-demo-values.yaml): `maxSurge: 2`
  (both frontend pods replaced at once, still `maxUnavailable: 0`) and
  readiness every 2 s. Each live value is read once (read_state) and the
  checks reuse it.

### Open points for later groups
- The CNPG operator CRDs are 1.3 MB. Client-side apply stores the whole
  object in an annotation (max 256 KB), so the ArgoCD Application
  "cnpg-operator" needs `ServerSideApply=true` (Group 2).
- The database demos (db-*.sh) need the database, which ArgoCD deploys in
  Group 2. Their live test happens then.

---

## Group 2 - ArgoCD: install, RBAC, AppProjects, app-of-apps

### Did
- **ArgoCD install (plain Helm, bootstrap)**: chart `argo-cd` 10.20.9 (ArgoCD
  v3.6.6), the newest stable entry in https://argoproj.github.io/argo-helm
  on 2026-12-12.
  - argocd/install/values.yaml: UI host `argocd.192.168.0.122.nip.io`,
    reconciliation 30 s (+ max 5 s jitter), self-heal backoff capped at 30 s,
    `server.insecure: true`, Dex and notifications off, ApplicationSet on,
    chart NetworkPolicies off, small resources, Application health check (Lua)
    for app-of-apps waves.
  - argocd/install/namespace.yaml: namespace `argocd` (Pod Security
    `restricted`; every ArgoCD container is compatible) + quota + LimitRange.
  - scripts/install-argocd.sh: `helm upgrade --install --wait`, pinned chart
    straight from the repo (`--repo`), header explains why ArgoCD does not
    manage itself.
- **ArgoCD RBAC** (configs.rbac): `policy.default: ""` (no access), local user
  `developer` = role `gitops-galaxy-readonly` (get applications + logs in
  project gitops-galaxy, get that project). Admin kept for setup; how to
  disable it is in values.yaml. The developer password is set by
  scripts/create-secrets.sh (`ARGOCD_DEVELOPER_PASSWORD` → bcrypt hash →
  argocd-secret).
- **AppProjects** (argocd/projects/): `platform` (CNPG operator + database),
  `cluster-base`, `cicd`, `gitops-galaxy` (Gitea repo only; app-dev/staging/prod
  only; no cluster-scoped kinds), and `default` locked down. The `bootstrap`
  project of the root app is in argocd/root-app.yaml.
- **App-of-apps**: argocd/root-app.yaml (applied once by hand) → argocd/apps/:
  cluster-base (wave 0), cnpg-operator (1), database (2), app-dev (2),
  jenkins (3). Projects are wave -1.
- **app-dev**: automated prune + selfHeal, `PruneLast`, `ApplyOutOfSyncOnly`,
  `RespectIgnoreDifferences`, ignoreDifferences on the frontend Deployment
  `/spec/replicas`, retry 5x with backoff 5 s ×2 up to 1 min. Every option is
  commented with the requirement it covers.
- **Chart addition for the PruneLast demo**: `pruneDemo` values +
  templates/prune-demo-configmap.yaml, a ConfigMap whose name contains a
  "generation"; the frontend loads it (envFrom). Enabled only in values-dev.yaml.
- **Demos**: argocd-status.sh, argocd-drift.sh, argocd-prune-last.sh,
  argocd-rbac.sh.
- **scripts/deploy-all.sh** (full install order) and **scripts/validate.sh**
  (offline checks; `--live` adds the read-only demos).

### Decisions
- **ArgoCD is not managed by ArgoCD.** Bootstrap needs a first installer anyway;
  a broken self-managed ArgoCD cannot sync its own fix; and keeping the
  `argocd` namespace and ArgoCD's objects out of every Application means no
  prune or deleted Application can remove ArgoCD. Upgrades = change the
  pinned version, run install-argocd.sh again.
- **TLS: plain HTTP behind the Ingress (`server.insecure: true`).** Everything
  is reachable only on the home network, there is no trusted certificate for
  `*.nip.io`, and a self-signed one only adds browser warnings and `--insecure`
  flags. The CLI uses `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext`. In production: TLS at the
  Ingress (e.g. cert-manager).
- **30 s reconciliation** (default 120 s + 60 s jitter) so a Git change shows
  within ~35 s. Drift in the cluster is seen at once (watch), and self-heal
  retries back off at most 30 s instead of 300 s.
- **Least privilege per AppProject**: each project lists only the source
  repos, namespaces and kinds its Applications render (plus Pod/ReplicaSet,
  added in Group 3 - see there) (checked against
  `helm template` output by validate.sh, step 5). Pods/PVCs/Secrets created by
  the CNPG operator are not ArgoCD's, so they are not listed.
- **No resources finalizer on any Application**: deleting an Application only
  stops management; nothing running is deleted by accident. Namespaces, the
  Jenkins PV/PVC and the StorageClass also carry `Prune=false,Delete=false`.
- **Multi-source Applications** for the CNPG charts: chart from the official
  repo, values from this repo (`$values`). The database app's second source
  also deploys `database/test-job.yaml` (directory `include`).
- **cnpg-operator**: `ServerSideApply=true` (1.3 MB CRDs) and ignoreDifferences
  on the webhook `caBundle` (written by the operator at runtime).
- **PruneLast demo commits to Git.** In GitOps a resource is pruned only when
  it leaves Git, so the demo must change Git. argocd-prune-last.sh commits and
  pushes one line (`pruneDemo.generation`) and refuses to run without `--push`.
- **Chart NetworkPolicies off**, for the same reason as Group 0: Minikube's
  default network plugin does not enforce them.

### Kubernetes RBAC vs ArgoCD RBAC
- **Kubernetes RBAC** (Role/ClusterRole + bindings, checked by the API server)
  decides what a ServiceAccount or user may do with Kubernetes objects. In
  this project: the ArgoCD components' rights come from the argo-cd chart
  (the controller can manage any resource, because it applies what the
  Applications contain); Jenkins' rights are in manifests/cicd/rbac.yaml.
- **ArgoCD RBAC** (argocd-rbac-cm, set in argocd/install/values.yaml under
  `configs.rbac`, checked by argocd-server) decides what a person or API token
  may do through the ArgoCD UI/CLI/API: which Applications they see, sync,
  delete. A user never gets Kubernetes rights from it.
- **AppProjects** sit between the two: they limit what an Application may
  deploy (repos, namespaces, kinds), whatever the controller's Kubernetes
  rights are.

### Problem / Fix
- **Problem:** the argo-cd chart creates 4 NetworkPolicies by default.
  **Fix:** `global.networkPolicy.create: false` (not enforced on Minikube;
  the project has no NetworkPolicies, Group 0).
- **Problem:** create-secrets.sh adds the developer password to
  argocd-secret, which Helm owns; a later `helm upgrade` could wipe it.
  **Fix:** checked the chart template: argocd-secret has no `data` block unless
  webhook secrets are set in values, so Helm never touches added keys.
- **Problem:** an Application's destination namespace must match its project.
  cluster-base deploys to many namespaces and has no single one.
  **Fix:** destination `cicd` as a default only; validate.sh checks that every
  namespaced object in those folders sets its own namespace.
- **Problem:** an empty `namespaceResourceWhitelist: []` can be read as
  "not set" (= all kinds allowed).
  **Fix:** the `default` project blocks namespaced kinds with an explicit
  `namespaceResourceBlacklist` of `*/*`.
- **Problem:** `argocd admin settings rbac can` exits non-zero both for "No"
  and for errors (e.g. no cluster connection). Counting every non-zero exit
  as "denied" would let the deny checks pass without any policy.
  **Fix:** argocd-rbac.sh reads the printed answer: `Yes`, `No`, anything
  else = ERROR (tested with an empty kubeconfig).
- **Problem:** child Applications have no health status of their own since
  ArgoCD v1.8, so app-of-apps sync waves would not wait for a child to be
  Healthy.
  **Fix:** the Lua health check for `argoproj.io/Application` from the
  ArgoCD docs, in `configs.cm`.
- **Problem:** `argocd account bcrypt` prints `Password: <hash>`.
  **Fix:** it reads the password from stdin; `grep -o '\$2[aby]\$.*'` keeps
  only the hash, and the password never appears on a command line.
- **Problem:** the chart's `helm test` Pod is a Helm hook of type `test`.
  **Fix:** checked: ArgoCD never applies test hooks (no sync phase), so the
  gitops-galaxy project does not need to allow `Pod`.

- **Problem (live test):** argocd-drift.sh made both drifts at once and
  checked only the last sync operation. ArgoCD healed them in TWO automated
  partial syncs 3 s apart (ConfigMap, then Service). The Application status
  keeps only the last operation, so the check saw only the Service and failed.
  **Fix:** the demo makes the drifts one after the other and waits for each
  self-heal sync, then checks that THAT sync applied only the drifted object
  (compared with the number of objects the app manages). The automated syncs
  are counted from the events (with Kubernetes' event `count`).
- **Problem (live test):** every `argocd login <host> --grpc-web --plaintext`
  asked "certificate is valid for ingress.local ... Proceed insecurely (y/n)?".
  The login command always tests TLS first, and without a port it tests
  `<host>:443`. nginx stream forwards 443 to ingress-nginx, which answers with
  its default certificate (checked in the v3.6.6 source,
  cmd/argocd/commands/login.go and util/grpc/grpc.go `TestTLS`).
  **Fix:** the server is given with port 80:
  `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext`.
  The TLS test then finds plain HTTP, and `--plaintext` needs no prompt.
  Changed everywhere the command is printed or documented.
- **Problem (live test):** argocd-status.sh failed "app-dev runs the newest
  commit of main" when run seconds after a push: ArgoCD polls Gitea only
  every ~30 s, so app-dev was still on the previous commit.
  **Fix:** if the revisions differ, the script asks ArgoCD for a refresh
  (`argocd.argoproj.io/refresh=normal` annotation) and waits up to 40 s for
  app-dev to be Synced at the new commit. When they already match, the check
  stays instant.

### Open points for later groups
- Users `ci` (Jenkins) and `image-updater` with scoped tokens (Prompt 2).
- app-staging / app-prod via ApplicationSet; the bootstrap project then also
  needs the kind `ApplicationSet`.
- Right after app-dev is created, ArgoCD can show the HPA as Degraded for
  up to a minute, until metrics-server has the first pod metrics.
- **Jenkins job has no SCM polling trigger** (manifests/cicd/jenkins-casc.yaml).
  The Application "jenkins" starts Jenkins now, but the Jenkinsfile is still
  the Project 5 version that deploys with kubectl. With `pollSCM` on, the job
  would build within a minute (a job without builds is built at the first
  poll), push git-SHA tags to Docker Hub, fail at the deploy stage and post to
  Slack. Prompt 2: new GitOps Jenkinsfile, then the trigger comes back.

---

## Group 3 - ArgoCD Image Updater

### Did
- **Image Updater** (chart `argocd-image-updater` 1.5.3 = Image Updater
  v1.5.1, newest in the argo-helm index on 2026-12-15), deployed by the new
  ArgoCD Application `image-updater` (wave 3, multi-source: chart +
  argocd/image-updater/values.yaml + the ImageUpdater object) in the new
  AppProject `image-updater` (only namespace argocd, only its CRD cluster-wide).
  - argocd/image-updater/values.yaml: check interval 30 s, commit author
    `argocd-image-updater`, commit message with `[skip ci]`,
    `createClusterRoles: false` (Role in argocd only), small resources.
  - argocd/image-updater/app-dev.yaml: ImageUpdater `app-dev` - semver,
    constraint `~1.0` (1.0.x only), only `X.Y.Z` tags, both images, Git
    write-back to `charts/gitops-galaxy/values-dev-images.yaml` on main,
    `ignoreTags: []` for rolled-back versions (Group 4).
- **Image tags moved** to charts/gitops-galaxy/values-dev-images.yaml (the
  one file the updater writes). values-dev.yaml has no tags any more, only a
  pointer; app-dev reads values-dev-images.yaml after values-dev.yaml.
- **ArgoCD account `image-updater`** (`apiKey`) with role `image-updater`
  (get + update on `gitops-galaxy/*`). No token is generated (see Decisions).
- **Git write-back login**: Secret argocd/image-updater-git from
  create-secrets.sh (`IMAGE_UPDATER_GIT_USERNAME` / `_TOKEN`, a separate
  Gitea token with repository write).
- **crane v0.22.1** in install-tools.sh (checksum-verified): pushes test
  versions without Docker.
- **Demos**: image-updater-status.sh, image-updater-patch.sh [version],
  image-updater-ignore.sh [minor] [major], shared helpers in
  scripts/demo/image-lib.sh. argocd-rbac.sh has the image-updater cases;
  validate.sh, deploy-all.sh and argocd-status.sh know the new Application.

### Decisions
- **One writer per file.** The Image Updater is the only writer of the image
  tags (values-dev-images.yaml). Jenkins (Group 4) never writes tags; it only
  adds rolled-back versions to `ignoreTags`. **Changed in Group 4** after the
  live test: forward updates by the Image Updater, rollbacks by Jenkins, only
  to the version the Image Updater itself would choose (a crashing version is
  never rolled back by the Image Updater v1.5.1). A separate file also keeps the
  comments of values-dev.yaml safe and keeps the PruneLast demo (which edits
  values-dev.yaml) away from the updater's commits.
- **No token for the `image-updater` account.** Image Updater v1.x never calls
  the ArgoCD API: it reads and patches Applications through the Kubernetes
  API with the Role from its chart (checked in the v1.5.1 docs and chart:
  no ArgoCD server setting exists any more). The account and its RBAC exist
  because the task asks for them; a token nobody uses would only be a
  credential that can leak. Both layers are documented in
  argocd/install/values.yaml and argocd/image-updater/values.yaml.
- **Installed as an ArgoCD Application**, not plain Helm: it is an add-on; if
  it breaks, ArgoCD still runs and deploys the fix from Git, and its
  configuration (ImageUpdater, ignore list) is versioned.
- **In the argocd namespace**: ImageUpdater objects must be in the same
  namespace as the Applications (Image Updater docs, "Option 1"). Only the
  updater's own objects are managed there.
- **Test images with crane, not Docker**: `crane mutate` copies the current
  dev images and sets `APP_VERSION=<new>` (the version the page shows) and the
  OCI version label. crane replaces an existing env value (checked in its
  source), so the page really shows the new version.
- **Next free version instead of a literal 1.0.1**: dev is already above
  1.0.1 after pipeline/demo runs, and a LOWER version is correctly never
  deployed. The demos take the next unused version (registry tags + ignore
  list) and accept a chosen version as an argument, refusing one that would
  prove nothing (not higher than dev, already used, wrong line).
- **Proof of "a check happened"**: the ImageUpdater status field
  `lastCheckedAt` (set after every cycle) and the log line
  `Processing results: ... images_updated=N` - no guessing with sleeps.
- **Docker Hub access is anonymous**: the images are public, and listing tags
  is not a "pull" in Docker Hub's rate limit.

### Problem / Fix
- **Problem:** the task text ("local user ... image-updater role") is written
  for Image Updater v0.x, which used the ArgoCD API with a token.
  **Fix:** checked the pinned v1.5.1 (docs, chart, source): it uses the
  Kubernetes API only. Account + RBAC created as asked, no token (above).
- **Problem:** the chart creates ClusterRoles by default (access to
  Applications in every namespace).
  **Fix:** `createClusterRoles: false` - a Role in argocd only; the project
  `image-updater` then needs no ClusterRole at all.
- **Problem:** the updater's check timer cannot be started from outside. A
  change of an annotation does not trigger a check (the controller only
  reacts to spec changes, `GenerationChangedPredicate`), and a Docker Hub
  webhook cannot reach the home network.
  **Fix:** the patch demo prints this and is allowed to take ~45-75 s. A spec
  change (e.g. a new `ignoreTags` entry) DOES trigger an immediate check - the
  Group 4 rollback uses that.
- **Problem:** kubeconform has no schema for the ImageUpdater kind of the
  pinned version.
  **Fix:** validate.sh converts the CRD of the pinned chart into a strict JSON
  schema (unknown fields rejected; a typo test failed as expected).
- **Problem:** after a demo the Image Updater has committed to Gitea, so the
  local main is behind.
  **Fix:** the patch demo prints "run git pull before your next commit".

- **Problem (live test):** the updater checked every 30 s but never updated:
  `applications=1 images_considered=0 images_skipped=2 images_updated=0`;
  1.0.1 on Docker Hub was never picked up. image-updater-ignore.sh still
  passed, because "nothing updated" was its only check.
  **Analysis (v1.5.1 source):** `images_considered=0` with `images_skipped=2`
  has exactly one cause in `pkg/argocd/update.go` (`UpdateApplication`): for
  each configured image, `ContainsImage` (registry-scanner `image.go`)
  finds no LIVE image with the same registry + name in the Application's
  `status.summary.images`; it is skipped with a debug-level message
  "seems not to be live in this application". The tag constraint, allowTags,
  the semver strategy and the registry are never reached. The Helm source
  type is fine (otherwise the app would be skipped, not its images).
  **Cause (live + ArgoCD v3.6.6 source):** `status.summary.images` was empty
  on EVERY Application. ArgoCD fills it only from Pod nodes of the resource
  tree (`controller/cache/info.go`, `populatePodInfo`), and it adds a child
  (ReplicaSet, Pod) to the tree only if the Application's AppProject permits
  that kind (`controller/appcontroller.go`, `getResourceTree`:
  `proj.IsResourcePermitted(...)`, `if !permitted { return false }`). Our
  least-privilege projects (Group 2) listed only the kinds in Git, so every
  tree stopped at the Deployment/StatefulSet/Cluster: no pods in the UI, no
  images for the Image Updater. Nothing in argocd/install/values.yaml was
  involved (exclusions, tracking and controller settings checked).
  **Fix:** `Pod` (and `ReplicaSet` where Deployments run) added to the
  projects gitops-galaxy, platform, cicd and image-updater, with a comment
  why. Applied through Git: the root app syncs the AppProjects; no ArgoCD
  reinstall. Trade-off: an Application in these projects could now also
  deploy a bare Pod/ReplicaSet from Git - acceptable, the sources stay
  limited to this repo and the pinned charts. Demos hardened: image-updater-ignore.sh now FAILS
  unless `images_considered=2` (the updater really compared both images);
  image-updater-status.sh checks the same and waits up to 60 s for the
  Deployment and up to 45 s for the first check cycle; image-updater-patch.sh
  prints the last result line when no commit arrives.
- **Problem (live test):** image-updater-ignore.sh, run ~70 s after the patch
  demo, failed its START check "app-dev is Synced/Healthy" (Synced/Progressing:
  the previous rollout was still settling); all real checks passed.
  **Fix:** `wait_synced_healthy` in lib.sh - the start check waits up to 60 s
  for Synced/Healthy before it fails. Used by every demo with this start
  check: image-updater-patch/-ignore, argocd-prune-last, argocd-drift,
  jenkins-run, jenkins-rollback.
- **Problem (live test):** one image-updater-ignore.sh run got an EMPTY page
  in its final page check (a single failed curl request), so the check failed
  although Git, the cluster and the page were all unchanged.
  **Fix:** `page_versions` in lib.sh retries up to 3 times, 2 s apart, before
  it returns an empty result. Every demo reads the page through this function.
- **Problem (live test):** jenkins-status.sh reported FAIL for "job exists",
  "DEMO_BROKEN parameter" and all 4 credentials, although Jenkins had them all
  (checked by hand with `curl -g`). Build #1 itself was correct: the loop guard
  skipped it as the first poll, result NOT_BUILT.
  **Cause:** the Jenkins JSON API query uses [ ] and { } (`?tree=jobs[name]`,
  `{0,8}`). curl treats them as its own URL glob patterns, so without `-g` it
  sends no request and returns nothing.
  **Fix:** `-g` (--globoff) on every curl call in jenkins-lib.sh (jget, jpost,
  queue poll). All Jenkins demos send their requests through these calls. The
  other demos use no [ ] or { } in their URLs.

### Open points for Group 4
- The pipeline adds a rolled-back version to `ignoreTags` in
  argocd/image-updater/app-dev.yaml; the next free patch already skips it.
- Checked live: the helmvalues write-back keeps the header comment of
  values-dev-images.yaml.

---

## Group 4 - Jenkins GitOps CI/CD pipeline

### Did
- **Jenkinsfile rewritten** (GitOps; no kubectl anywhere):
  loop guard -> prepare (next free X.Y.Z) -> test + Kaniko build + Trivy DB
  download (in parallel) -> Trivy scan -> publish (crane) -> wait for the
  Image Updater's Git commit -> ArgoCD sync + watch -> health check through
  the Ingress -> record the result in the Application app-dev (Git).
  Failure after publish -> **rollback**, two Git commits by Jenkins: 1/2 puts
  the version into `ignoreTags`; after the live ImageUpdater has it, 2/2 sets
  both image tags to the version the Image Updater itself would choose
  (`ci/rollback-target.sh`); ArgoCD deploys it, health check again; the build ends FAILED with "ROLLBACK SUCCEEDED".
  (First design: only ignoreTags, the Image Updater writes the tags back -
  does not work for a crashing image, see Problem / Fix.)
  Slack: SUCCESS / BLOCKED / ROLLED_BACK / ROLLBACK_FAILED.
- **ci/ scripts** (each with a header, run in a named build-pod container):
  `gitops.sh` (all Git reads/writes: version line, ignoreTags, tags on main,
  wait for the updater, commit ignoreTags + spec.info with push retries,
  `rollback` = the tags commit of a rollback), `rollback-target.sh` (the
  version the Image Updater would choose; rules read from the ImageUpdater
  file, numeric version sort), `next-version.sh`, `argocd.sh` (whoami,
  refresh, deploy, wait-info).
  `scripts/smoke-test.sh` got an optional Host header (SMOKE_HOST).
  `ci/load-test.js` removed (no load-test stage, decision 4 of the design).
- **Build pod** (ci/build-agent-pod.yaml): every image pinned (alpine 3.25.0,
  kaniko v1.24.0-debug, trivy 0.77.0, crane/debug v0.22.1, argocd v3.6.6);
  k6 removed; new containers `crane` and `argocd`; quota comment updated.
- **ArgoCD user `ci`** (apiKey) + role `ci`: get + sync on `gitops-galaxy/*`,
  get on `bootstrap/root`, get on the AppProjects `gitops-galaxy` and
  `bootstrap` (added after the live test, see Problem / Fix), get on
  `image-updater/image-updater` + its project (rollback: read the live
  ImageUpdater). 27 allowed/denied cases for ci in argocd-rbac.sh (now 55 cases). Token: `scripts/create-ci-token.sh` (admin login) ->
  Secret cicd/jenkins-argocd-token -> Jenkins credential `argocd-ci-token`.
- **Jenkins (JCasC)**: credentials `gitea-write` (new JENKINS_GIT_WRITE_TOKEN)
  and `argocd-ci-token`; job with parameter DEMO_BROKEN, **pollSCM every
  minute**, `lightweight(false)`. The StatefulSet mounts both Secrets in one
  folder (projected volume; the token Secret is optional at start).
- **spec.info in argocd/apps/app-dev.yaml** ("Pipeline build", "Pipeline
  result"): written by the pipeline, applied by the root app.
- **Demos**: jenkins-status.sh (~15 s, incl. Jenkins' own Jenkinsfile linter),
  jenkins-run.sh [--commit], jenkins-rollback.sh, jenkins-loop-guard.sh --push;
  helpers in jenkins-lib.sh. argocd-prune-last.sh commits with `[skip ci]`.
- **validate.sh section 7**: Groovy syntax (groovy-syntax from
  `install-tools.sh --groovy`), names that must match across files, next-version
  cases, gitops.sh against a throw-away local repository (edited files must
  pass kubeconform -strict and yamllint).

### Decisions
- **Who writes the tags (changed after the live test):** forward updates =
  the Image Updater; rollbacks = Jenkins, and ONLY to the version the Image
  Updater itself would choose. Jenkins also writes ignoreTags
  (argocd/image-updater/app-dev.yaml) and spec.info (argocd/apps/app-dev.yaml).
  The first design ("one writer per file": the Image Updater writes every
  tag) cannot roll back a crashing version - see Problem / Fix.
  - **Why Jenkins and the Image Updater never fight:** `ci/rollback-target.sh`
    uses the Image Updater's own rule (semver strategy: highest tag inside the
    constraint, allowed by allowTags, not in ignoreTags - all read from
    argocd/image-updater/app-dev.yaml, nothing hard-coded). After the rollback
    the Image Updater finds its best version already live -> no update, no commit.
  - **Evidence (live, before the code change):** the same rollback made by
    hand - commit 1e8b8cf set both tags 1.0.4 -> 1.0.2, ignoreTags kept
    [1.0.4, 1.0.3]. After 60 s app-dev Synced/Healthy, status.summary.images
    only `galaxy-backend:1.0.2` + `galaxy-frontend:1.0.2`; Image Updater
    3 cycles `images_considered=2 images_updated=0 errors=0`; `git pull`: no
    new bot commit.
  - **Two commits, in this order** (first design: one commit - see the race
    in Problem / Fix): 1/2 ignoreTags, wait until the LIVE ImageUpdater
    ignores the version and the Image Updater has run with it, 2/2 the tags.
    `gitops.sh rollback` refuses to write the tags while the version is not
    ignored on main. The target is worked out again on every push retry,
    from the freshly fetched main.
  - **The wait reads the live object** (`argocd app get-resource
    image-updater --kind ImageUpdater` = RBAC `get`, read straight from the
    cluster), not the Application's sync revision: it is the exact fact
    needed and needs no Git history in the argocd container. Then it waits
    for `status.lastCheckedAt` later than that moment. Checked in the v1.5.1
    source: runs of one ImageUpdater never overlap and each reads the object
    once at its start, so after that no run with the old list is left.
    `status.observedGeneration` is NOT usable: it is set from a fresh read at
    the END of a run, so a run that started with the old list also reports
    the new generation.
  - **Timeout (90 s)**: the tags are written anyway; 60 s later Git is read
    again, and if the Image Updater changed the tags, they are written once
    more (logged as WARNING).
  - **The version must exist for BOTH images** (one tag list per image from
    `crane ls`): backend and frontend always run the same version.
  - **Versions are compared numerically** per field (1.0.10 > 1.0.9). The
    practice runs will soon pass 1.0.9.
  - The rollback no longer waits for the Image Updater (up to 150 s before).
- **Images reach Docker Hub only after tests + scan.** Kaniko builds into a
  tar file (`--no-push`), Trivy scans the tar, crane pushes. Reason: any new
  1.0.x tag on Docker Hub is deployed by the Image Updater - a tag pushed
  before the scan could go live even if the scan fails.
- **Publish in two phases** (changed after the live test, see Problem / Fix):
  1. upload both images as `ci-build-<N>` (not X.Y.Z - the Image Updater
  ignores it); 2. `crane tag` both as X.Y.Z IN PARALLEL (two background
  jobs, the step fails if either fails; one after the other took 2-3 s each).
  The log shows the real gap between the two tags in ms (each job notes
  /proc/uptime when its tag exists - 10 ms steps; `date +%N` may be missing
  in the busybox of the crane image). Docker Hub cannot tag two repositories
  at once, and no order of the two tags closes the gap (an Image Updater run
  reads backend, then frontend; either tag can fall between). So a run CAN
  still see only one of them - now only in the gap (well under 1 s) of every
  30 s interval instead of ~11 s. Then it writes the other one 30 s
  later; the pipeline's "Image Updater" stage waits until Git has BOTH, and
  the deploy check needs both - so a split commit costs time, never a wrong
  result. jenkins-run.sh prints (information) whether both came in one commit.
- **DEMO_BROKEN**: phase 1 also makes `ci-build-<N>-broken` = a copy with
  `crane mutate --cmd` that exits at once; phase 2 tags that copy as X.Y.Z.
  App code and Dockerfiles stay untouched.
- **Failure detection** (ci/argocd.sh deploy, checked in the v3.6.6 source):
  a Degraded Deployment fails the sync operation (gitops-engine
  sync_context.go), so "Degraded" or "operation Failed" = deploy failed.
  Success needs Synced + operation Succeeded (incl. the PostSync release
  check) + both Deployments Healthy + pods ONLY on X.Y.Z (status.summary.images
  - works since the Group 3 AppProject fix). The HPA's health is not used:
  right after a rollout it can be Degraded for a moment (no metrics yet).
- **Rollback deploy stops an older running sync** (`argocd app terminate-op`,
  RBAC action sync): app-dev's syncPolicy.retry keeps retrying the broken
  version for ~2 min, and a running operation blocks a new sync. A 20 s
  grace period ignores Degraded/Failed states left from before the new sync.
  Tested offline with a mocked argocd CLI (good, broken, rollback with a
  retrying old operation, auto-sync already running, timeout).
- **Loop guard on the controller** (no pod for a skipped build): commits by
  `argocd-image-updater` / `jenkins-gitops-galaxy`, or with `[skip ci]` in
  the title, do not need a build. Builds started by hand always run. A
  polling build with an empty change log (first poll of a job without
  builds) is skipped too. `[skip ci]` counts anywhere in the FULL message
  (title or body). Checked in the source: the loop guard reads the git
  plugin's `GitChangeSet.getAuthorName()` (the COMMITTER name by default) and
  `getComment()` (the full message) - approved in JCasC, see Problem / Fix;
  RunWrapper.getChangeSets and the ChangeLogSet getters are on the sandbox
  whitelist; lightweight(false) makes the Jenkinsfile checkout record the
  change log (workflow-cps CpsScmFlowDefinition, setChangelog(true)).
- **The path filter from the first proposal was dropped**: the Group 4 brief
  lists only bot authors and [skip ci]. A commit that needs no build can say
  `[skip ci]` (the prune demo does). An empty commit then also shows "code
  change triggers pipeline" (jenkins-run.sh --commit).
- **Polling every minute** (`* * * * *`): Gitea cannot reach Jenkins on the
  home network (no webhook); one `git ls-remote` per minute is a tiny request;
  1 minute is the shortest cron step. Jenkins keeps the polled head in memory
  (WorkflowJob.poll), so one new commit starts at most one build.
- **ArgoCD access in the pipeline**: the argocd CLI from the image
  `quay.io/argoproj/argocd:v3.6.6` (the image ArgoCD itself runs - no extra
  download or disk). The image has no jq, so a pinned jq 1.8.2 (static,
  SHA-256 from the release) is downloaded per build (2 MB). Copying the
  265 MB argocd binary into every workspace was rejected (disk).
- **ci RBAC = the agreed rights + read-only additions from the live test:**
  get on the AppProjects gitops-galaxy, bootstrap, image-updater (every
  `argocd app get` reads the project) and get on image-updater/image-updater
  (refresh + read the live ImageUpdater during a rollback). No sync, update
  or delete on anything outside gitops-galaxy/*.
- **Trivy database not cached**: the only volume in cicd is Jenkins' home; a
  build pod mounting it could read Jenkins' secrets (master key). The
  download runs in parallel with the build instead.
- **Two Gitea tokens for Jenkins**: GITEA_TOKEN (read: checkout, polling,
  reads of main) and JENKINS_GIT_WRITE_TOKEN (only the pipeline's commits).
  Git logins go through GIT_ASKPASS - never in a URL or on disk.
- **ci token outside secrets.env**: ArgoCD generates it, so a script stores it
  straight in its own Secret (valid 180 days, renewed by running the script
  again). Its own Secret, so create-secrets.sh never overwrites it.

### Live evidence (rollback of a crashing version)
- **Build #14** (DEMO_BROKEN, 1.0.6): the broken 1.0.6 was detected
  (Deployment Degraded at 310 s of the build).
- **Rollback commits:** 1/2 9410229 (1.0.6 into ignoreTags) -> the pipeline
  waited for the live ImageUpdater -> 2/2 68f6c38 (tags back to 1.0.5); both
  by jenkins-gitops-galaxy.
- **The Image Updater agreed:** no tag commit by it after 1/2; afterwards 4
  runs with `images_updated=0`.
- **Result:** app-dev Synced/Healthy on 1.0.5, page shows 1.0.5,
  "ROLLBACK SUCCEEDED" in the log, build FAILED (as designed).
- **Loop guard:** build #15 skipped all 5 rollback-related bot commits
  (titles > 72 characters); jenkins-loop-guard.sh PASS (4 verdicts, 40 s).
- One check failed (spec.info timing) and two side findings (split tag
  commit, wrong skip reason): see Problem / Fix.
- **Build #18** (jenkins-run.sh, 1.0.7): SUCCESS; page and spec.info correct.
  Two findings (Synced/Progressing right after the run; tags 5 s apart, split
  updater commit): see Problem / Fix.
- **Build #20** (jenkins-rollback.sh, 1.0.8 DEMO_BROKEN): full PASS incl.
  spec.info "rolled back"; both 1.0.8 tags in ONE Image Updater commit
  (104d1bd); afterwards 3 Image Updater runs with `images_updated=0`.
- **Build #23** (jenkins-run.sh, 1.0.9): SUCCESS. Publish: gap between the
  two parallel `crane tag` calls 49 ms; both 1.0.9 tags in ONE Image Updater
  commit (3007f99 records the run). The end check waited for Healthy: app-dev
  was Progressing for 40 s, then Healthy; afterwards the HPA showed
  `ScalingActive=True ValidMetricFound` - this confirms the HPA cause of the
  build #18 finding (no metrics for the new pods right after a rollout).
- **Build #25** (jenkins-rollback.sh, 1.0.10 DEMO_BROKEN) - the text-sort edge
  case seen live: 1/2 fa6a741 (1.0.10 into ignoreTags, jenkins-gitops-galaxy)
  -> the Image Updater wrote 1.0.9 itself in 5b3bdec (argocd-image-updater)
  -> Jenkins' 2/2 had nothing to change and made NO commit -> bb10725 records
  "rolled back to 1.0.9". The rollback worked: app-dev Healthy on 1.0.9,
  "ROLLBACK SUCCEEDED". The demo itself failed (missing 2/2 commit) and the
  2/2 log line was misleading: see Problem / Fix.
- **Build #27** (jenkins-run.sh --commit, polling, 1.0.11): PASS; publish gap
  200 ms, both tags in ONE Image Updater commit; Slack "Deployed".
- **Build #30** (jenkins-rollback.sh, 1.0.12 DEMO_BROKEN): full PASS, normal
  case (2/2 commit by jenkins-gitops-galaxy); spec.info "FAILED: 1.0.12 -
  rolled back to 1.0.11" visible in the ArgoCD UI; Slack "Deploy failed -
  automatically rolled back".

### Problem / Fix
- **Problem:** a Secret that does not exist yet (the ci token on a fresh
  cluster) would block the Jenkins pod, but ArgoCD must run before the token
  can exist. **Fix:** projected volume with `optional: true` for the token;
  checked in the JCasC source that a missing `${readFile:...}` file only logs
  a warning and gives an empty value. The pipeline stops in "Prepare" with
  "run scripts/create-ci-token.sh".
- **Problem:** `argocd app wait --health` / `argocd app sync` alone cannot
  tell "already synced to the old commit" from "synced to the new one", and
  `--operation` does not check the result. **Fix:** ci/argocd.sh watches the
  facts itself (operation revision == sync revision, Deployment health, image
  tags of the running pods).
- **Problem:** the offline check cannot run Jenkins' declarative validator.
  **Fix:** Groovy syntax offline (validate.sh), Jenkins' own linter
  (`/pipeline-model-converter/validate`) in jenkins-status.sh live, and a
  consistency check of names across files.
- **Problem (while editing):** archive.apache.org was not reachable for Groovy.
  **Fix:** the Groovy jar from Maven Central (SHA-512 checked).
- **Problem (live, build #4 and #7):** stage Deploy and the rollback failed
  with `PermissionDenied: projects, get, gitops-galaxy, sub: ci` (exit 20).
  **Cause:** the argocd CLI (v3.6.6, `app get`, every `-o` format) also calls
  ProjectService.Get for the Application's project (to read its sync windows).
  The offline check only covered the server side of Application Get/Sync.
  **Fix:** `p, role:ci, projects, get, gitops-galaxy` and `... bootstrap`
  (read only). All calls the pipeline makes were then traced in the v3.6.6
  source, so no other right is missing:
  `account get-user-info` = none; `app get [--refresh] [-o json|tree]` =
  applications get + projects get (tree adds ResourceTree = applications get,
  and the public settings call); `app sync --async` = applications get +
  sync (projects/override only with --local, --revision or --diff-changes -
  not used); `app terminate-op` = applications sync.
- **Problem (live, build #7, DEMO_BROKEN 1.0.4):** Jenkins committed
  ignoreTags [1.0.4, 1.0.3] (15a61e7), the live ImageUpdater had it - but for
  11+ hours every cycle said `images_updated=0`: Git stayed on 1.0.4,
  app-dev Synced/Degraded, the page still served 1.0.2 (old pods).
  **Cause (checked in the v1.5.1 source):** `UpdateApplication` takes the
  CURRENT tag from the live images (`app.Status.Summary.Images`) with
  `ContainsImage(img, checkVersion=false)` = the FIRST entry with the same
  image name. ArgoCD builds that list from all pods (old and new ReplicaSet)
  and sorts it as text (`sort.Strings` in ApplicationTree.GetSummary):
  `galaxy-backend:1.0.2` comes before `galaxy-backend:1.0.4`. So the current
  tag is 1.0.2 = the best allowed version -> "no update needed" -> Git is
  never set back. The earlier 1.0.3 rollback worked only because 1.0.3 was a
  HEALTHY image, so only 1.0.3 was live. `forceUpdate` does not help: it only
  adds an image that is NOT live at all. No v1.5.1 setting compares with Git.
  **Fix:** Jenkins writes the rollback tags itself (decision above).
  **Recovery:** the commit 1e8b8cf by hand (both tags -> 1.0.2, [skip ci]).
- **Problem (live, build #10):** a full build ran (1.0.5, SUCCESS) for the
  commit 68faf55 although its title ended with "[skip ci]". The loop guard
  log showed the title cut at about 72 characters, without "[skip ci]".
  **Cause (checked in the git plugin source, GitChangeSet.java):**
  `getMsg()` returns the TITLE cut by `splitString(title, TRUNCATE_LIMIT=72)`
  at the last space before character 72, unless the global git setting
  `showEntireCommitSummaryInChanges` is on (default off). The full message is
  `getComment()`. Same check for the author: `entry.author` is a Jenkins
  USER found by the commit's name; when no such user exists, the plugin
  creates one from the e-mail's local part, so `author.fullName` is then the
  e-mail part, not the name (consistent with the log of build #10, which
  shows a short user name, not the name in the commit). For
  `jenkins-gitops-galaxy` (jenkins@gitops-galaxy.local) it would be
  "jenkins" - the bot rule would fail, and the rollback titles (> 72
  characters) would lose "[skip ci]" too: every rollback would start a new
  build. `argocd-image-updater` only worked because its e-mail part is the
  same as its name.
  **Fix:** the loop guard reads `entry.comment` (full message: "[skip ci]" in
  the title OR the body counts) and `entry.authorName` (the name in the
  commit). Neither getter is on the sandbox whitelist (an SCM Jenkinsfile
  always runs in the sandbox - CpsScmFlowDefinition), so JCasC approves
  exactly these two signatures (`security.scriptApproval.approvedSignatures`;
  checked: ScriptApproval is `@Symbol("scriptApproval")` with a
  `setApprovedSignatures` setter, which REPLACES all approvals on each start).
  Not chosen: `showEntireCommitSummaryInChanges` - it gives the full TITLE
  only (no body) and does not fix the author.
  **Tests:** validate.sh checks that the change log uses the two approved
  getters (not entry.msg / entry.author), and runs the rule itself, cut out of
  the Jenkinsfile, with Groovy (`groovy-run`, from install-tools.sh --groovy):
  a 130-character title with [skip ci] at the end (and that the 72-character
  cut loses it), [skip ci] only in the body, both bot names, a user called
  "jenkins". jenkins-loop-guard.sh now pushes four commits (two bots, a
  104-character title, a body-only marker).
- **Problem (live, build #14):** jenkins-rollback.sh failed ONE check:
  spec.info still said "FAILED: 1.0.6 - rolling back" (a few minutes later it
  showed the final result). The final record commit (326a97a) was pushed,
  but rollback() did not refresh root and wait, like the success path does.
  **Fix:** after the last record, rollback() refreshes root and waits (90 s)
  for spec.info "Pipeline result" (a delay only warns - the rollback is done).
  jenkins-rollback.sh and jenkins-run.sh wait up to 60 s for spec.info
  (`wait_pipeline_result` in image-lib.sh) before they fail.
- **Problem (live, build #14):** Publish pushed backend 1.0.6 at 166 s and
  frontend 1.0.6 at 177 s. An Image Updater run in between committed the
  backend alone (0c7fa66 "zeek14/galaxy-backend: 1.0.5 -> 1.0.6"), the
  frontend followed in 34013cc - Git briefly had mixed versions.
  **Fix:** Publish in two phases (decision above): the gap between the two
  X.Y.Z tags goes from ~11 s to well under 1 s.
- **Problem (live, build #18):** with the two `crane tag` calls one after the
  other, the log said "both 1.0.7 tags created within 5 s" (2-3 s each), and
  the Image Updater split the commit again (54a3160 + 1673e8b).
  **Fix:** both `crane tag` calls run in parallel; the log shows the real gap
  ("gap between them: N ms"). Tested offline (dash, a fake crane): both
  succeed -> gap printed; backend or frontend fails -> the step fails and
  names the image.
- **Problem (live, build #18):** jenkins-run.sh failed "app-dev is
  Synced/Healthy (Synced/Progressing)" after the build; the pipeline had seen
  Synced/Healthy at 261 s.
  **Cause (checked in the v3.6.6 source, gitops-engine pkg/health/health_hpa.go):**
  right after a rollout the new pods have no metrics yet (metrics-server
  scrapes them only every few tens of seconds), so the HPA sets
  `ScalingActive=False, reason FailedGetResourceMetric`. ArgoCD reports that
  as **Progressing** for a grace period of 2 min
  (`hpaMetricFailureGracePeriod`), only after that as Degraded. The
  Application's health is the worst of its resources -> Progressing. The
  spec.info commit itself changes no live resource (Application metadata);
  it only made ArgoCD recompute the status at that moment. Hooks are not the
  cause: they run only during a sync, and a spec.info change does not make
  app-dev OutOfSync. The pipeline's own deploy check does not use the HPA's
  health on purpose (decision "Failure detection").
  To confirm live (optional): right after a pipeline run,
  `kubectl get application app-dev -n argocd -o json | jq -c '.status.resources[] | select(.health.status != "Healthy") | {kind, name, health}'`
  and `kubectl describe hpa -n app-dev` (condition ScalingActive).
  **Fix:** jenkins-run.sh and jenkins-rollback.sh (end checks),
  argocd-status.sh and image-updater-status.sh use `wait_synced_healthy`
  (up to 60 s; returns at once when healthy) instead of one read.
- **Problem (live, build #16):** a polling build with an EMPTY change log was
  skipped with "first poll of this job" - wrong: #15 before it had 5 commits.
  **Cause (checked in the source):** the git plugin's polling
  (GitSCM.compareRemoteRevisionWithImpl) compares the newest commit on main
  with the checkout data (BuildData) of `project.getLastBuild()` - the NEWEST
  build, also a running one. If that build has not recorded its checkout yet,
  `getBuildData()` walks back to an older build. So a poll right after #15
  started (before its Jenkinsfile checkout was recorded) compared main with
  #14, found it "not built" and queued #16. #15 then built exactly those
  commits; #16's change log is computed against #15 (computeChangeLog with
  the previous build's BuildData) and is empty. (The workflow plugin's
  `pollingBaselines` are not used by the git plugin's polling.)
  **Fix:** the reason is now accurate: "first build of this job" only when
  there is no previous build; otherwise "no new commits since build #N - it
  already built them (the poll overlapped with its start)", plus a log line
  with the timing (this build started N s after #N started, #N took M s).
  Skipping stays the result. validate.sh tests both reasons.
- **Problem (live, build #25):** in the 1.0.9 -> 1.0.10 edge case the Image
  Updater wrote 1.0.9 before Jenkins' 2/2, so 2/2 made no commit. Two
  defects: (1) the pipeline still logged ">>> [Rollback] 2/2 main commit
  5b3bdec: image tags = 1.0.9" - 5b3bdec is the Image Updater's commit, so
  the line read as if Jenkins had made it; (2) jenkins-rollback.sh required a
  2/2 commit, printed FAIL and stopped before the cluster, page and spec.info
  checks.
  **Fix:** (1) `ci/gitops.sh rollback` now prints
  `<target>|<commit>|new|none|<author>`; when nothing changed it looks up the
  last commit of values-dev-images.yaml on main and the Jenkinsfile logs
  "2/2: no commit needed - main already has 1.0.9 (commit 5b3bdec by
  argocd-image-updater)". (2) jenkins-rollback.sh never stops at the Git step:
  it accepts exactly the documented edge case (no 2/2 commit, ONE tag commit
  after 1/2, by argocd-image-updater, setting the previous version, broken
  version sorts first as text), labels it "EDGE CASE", checks the pipeline log
  line, and then runs the live ignoreTags, cluster, page and spec.info checks
  in both cases. validate.sh tests the edge case offline (a fake updater
  commit between 1/2 and 2/2).
- **Problem (review, before the live run): race in the one-commit rollback.**
  The Image Updater reads ignoreTags from the LIVE ImageUpdater, which ArgoCD's
  Application "image-updater" applies up to ~35 s after the commit. In that
  window the broken version X is still allowed: live tags 1.0.5 (old pods) +
  1.0.6 (crashing), current = first as text = 1.0.5, best allowed = 1.0.6 ->
  update -> it writes 1.0.6 over the rollback tags. Checked in the v1.5.1
  source: the write-back fetches main first and commits whenever the file
  differs (pkg/argocd/git.go, commitChangesGit/writeOverrides). The manual
  recovery did not hit this only because 1.0.4 had been ignored for hours.
  **Fix:** two commits + wait (decision above); ci may read
  image-updater/image-updater. Between 1/2 and 2/2 Git still has X as tags,
  so in the window the Image Updater has nothing to change (same file ->
  "skipping commit").

### Open points
- Closed here (from earlier groups): the Jenkinsfile no longer deploys with
  kubectl; Jenkins has a write token; the polling trigger is back; user `ci`
  has a scoped token; the build pod images are pinned.
- Jenkins plugins are still not version-pinned (plugins.txt), and the jnlp
  image comes from the Kubernetes plugin's default. python:3.12-slim stays a
  moving patch tag (the same as the app images).
- Kaniko is archived upstream (v1.24.0 is the last release); it still works.
- Pipeline time to be measured live (expected 5-8 min); the slowest parts are
  the two Kaniko builds and the Image Updater's 30 s interval.
- Every build leaves a `ci-build-<N>` tag on Docker Hub (DEMO_BROKEN also
  `ci-build-<N>-broken`): harmless, ignored by the updater, the next version
  and the rollback target (non-X.Y.Z). Docker Hub does not support deleting
  tags through the registry API (crane delete), so they stay.
- **Known limitation - Image Updater v1.5.1 text sort:** with two versions
  live at once (during a rollout), the "current" tag is the first one in
  ArgoCD's text-sorted image list, and as text "1.0.10" < "1.0.9". Example:
  1.0.10 crashes and the old 1.0.9 pods keep running; Jenkins writes 1.0.9;
  until the 1.0.10 pods are gone, the Image Updater reads 1.0.10 as current,
  computes 1.0.9 as best and writes 1.0.9 - which Git already has. Checked in
  the v1.5.1 source (pkg/argocd/git.go, writeOverrides): when the file would
  not change, it logs "target parameter file and marshaled data are the same,
  skipping commit" - so NO extra commit and never a version change. (The log
  still counts images_updated for that run.) One visible effect: in this edge
  case the Image Updater can write the target right after rollback commit 1/2,
  before Jenkins' 2/2; 2/2 then changes no tags and makes no commit. Seen
  live in build #25 (1.0.10, see Live evidence). jenkins-rollback.sh accepts
  exactly this case and labels it "EDGE CASE". Only Jenkins' own choice must sort
  numerically - it does.
- **Forward deploy of a crashing X (before the rollback) - checked, no harm:**
  the Image Updater already wrote X. Live are the old O + X; current = first as
  text. Normal (O < X as text): current O, best X -> "update" to X -> the file
  already has X -> no commit (images_updated is still counted in its log).
  Edge (1.0.9/1.0.10): current X = best -> nothing. Best can only be X, so it
  can never write anything else; it never writes ignoreTags.

---

## Group 5 - Multiple environments + secret management (Vault / External Secrets)

Design agreed on 2026-12-16 (built in steps 5a-5f, each step live-tested
before the next; a VM snapshot is taken between steps):
- **Vault:** standalone, Raft integrated storage on a 1Gi volume, Shamir
  1 share / threshold 1, manual unseal (scripts/vault-init.sh,
  scripts/vault-unseal.sh). Not dev mode: dev mode keeps everything in memory
  and loses it on every pod restart / VM boot.
- **Environments:** three Application files (app-dev, app-staging, app-prod),
  no ApplicationSet - Jenkins edits spec.info per file, and app-dev is not
  migrated under an ApplicationSet on a live cluster.
- **Promotion:** dev (Image Updater) -> staging -> prod by Jenkins commits,
  only the version that passed dev; prod automatically after staging passes,
  pipeline parameter `PROMOTE_TO_PROD` (default true).
- **Scope:** DB credentials per environment through Vault + ESO first
  (5a-5e). 5f, decided after 5e passed live: kept light - one demo, the
  password rotation through Vault (isolation is already shown by
  envs-status.sh and vault-status.sh).
- **Steps:** 5a Vault + ESO installed (empty) · 5b init/unseal/configure ·
  5c database secrets from Vault, pg_hba, managed roles · 5d chart +
  staging/prod Applications · 5e Jenkins promotion · 5f password rotation demo.

### Step 5a - Did
- Namespaces `vault` and `external-secrets` (Pod Security restricted,
  Prune=false/Delete=false), each with a ResourceQuota and a LimitRange;
  `vault` is the only namespace besides `database` that may create a PVC
  (one, max 1Gi).
- AppProject `secrets` (argocd/projects/secrets.yaml): sources = the official
  HashiCorp and External Secrets Helm repos + this repo; destinations = only
  vault and external-secrets; kinds = exactly what the two charts render.
- Application `vault` (wave 1): chart vault 0.35.0 (Vault 2.2.2), values in
  vault/values.yaml. Application `external-secrets` (wave 1): chart
  external-secrets 2.15.0 (ESO v2.15.0), values in external-secrets/values.yaml.
- Vault UI Ingress `vault.192.168.0.122.nip.io` (manifests/ingress/ingress.yaml,
  Application cluster-base); cluster-base may now deploy into vault and
  external-secrets (quotas, Ingress).
- deploy-all.sh and argocd-status.sh: the two new Applications in their lists.
  argocd-rbac.sh: 6 new cases (developer / image-updater / ci cannot see
  project `secrets`; admin can) - 61 cases.
- validate.sh: renders both charts + kubeconform, checks that the chart
  versions in validate.sh are the ones pinned in argocd/apps/ (all five
  third-party charts), that ESO installs no cluster-wide store kinds, the
  AppProject fence for both renders, and a new offline Pod Security
  "restricted" check of the vault/ESO pod templates.

### Step 5a - Decisions
- **Versions checked on 2026-12-16** in the official Helm indexes (not from
  memory): vault chart 0.35.0 (created 2026-11-30, appVersion 2.2.2),
  external-secrets chart 2.15.0 (2026-11-10, appVersion v2.15.0). The ESO
  v2.15.0 CRDs serve only `external-secrets.io/v1` (v1beta1 not served).
  Vault's license is the Business Source License 1.1 (allowed for this use);
  OpenBao is the MPL-licensed fork if that matters later.
- **Vault readiness = "the server answers", also while sealed**
  (`/v1/sys/health?standbyok=true&sealedcode=204&uninitcode=204`).
  Checked in the source, not assumed: the root Application's sync waits for
  the child Applications of a wave to be Healthy before the next wave
  (argocd/install/values.yaml has the Application health check; in
  gitops-engine `sync_context.go` tasks that are still "running" - not yet
  Healthy - block the next wave; only the LAST wave is not waited for). With
  the chart's default probe (`vault status`, fails while sealed) a sealed
  Vault after each VM boot would freeze root at wave 1, and with it app-dev,
  jenkins and image-updater (Jenkins' spec.info commits would never be
  applied). Sealed/unsealed is checked where it matters: vault-status.sh
  (5b) and the ExternalSecrets (5c+).
- **Vault in wave 1, not last:** on a fresh install the database and app
  (wave 2) will need Vault; a last-wave Vault would deadlock them.
- **Raft config in `server.standalone.config`** (not `server.ha` with one
  replica): no extra active/standby Services and no PodDisruptionBudget for
  a single pod. The chart adds `disable_mlock = true` itself (checked in
  `_helpers.tpl`), so no IPC_LOCK capability is needed and the pod meets
  "restricted". `node_id = "vault-0"` is fixed so the Raft node id is
  readable.
- **updateStrategy OnDelete kept** (chart default): a values change never
  restarts Vault by itself; every restart seals it, so a restart is a
  deliberate manual step (delete vault-0, then vault-unseal.sh).
- **Injector off, separate "vault-ui" Service off:** ESO copies secrets into
  Kubernetes Secrets, so pods need no Vault sidecar; the UI is on the normal
  `vault` Service and reached through the Ingress.
- **ESO least privilege:** ClusterSecretStore, ClusterExternalSecret,
  ClusterGenerator, ClusterPushSecret and PushSecret are switched off (both
  the CRD and the controller switch, as the chart requires). One namespaced
  SecretStore per namespace with its own Vault role comes in 5b/5c. Limit:
  the ESO controller itself can still write Secrets in every namespace (chart
  default; `scopedNamespace` supports only one namespace).
- **ESO Application:** `ServerSideApply=true` (two CRDs are ~380 KB, above the
  256 KB last-applied limit), ignoreDifferences on the webhook `caBundle` and
  on the data of the Secret `external-secrets-webhook` (both written at
  runtime by the cert-controller), like cnpg-operator.
- **Quotas:** vault 250m / 512Mi requests, external-secrets 250m / 640Mi
  (room for one extra pod of each during an upgrade). Total request quotas
  now 12 of 14 CPU. **Changed from the design:** helm-demo stays at 1.5 CPU -
  its worst case is ~0.9 CPU (3+2 frontend, 1+2 backend, hook + test pod),
  and the values demo raises resources, so 1 CPU would leave no headroom for
  the Group 1 demos.
- **Free disk (live 2026-12-16):** 27G of 39G free on the VM; images 2.2 GB,
  the Minikube node volume 6.2 GB. Step 5a adds two images (~0.3 GB) and a
  1Gi volume.

### Step 5a - Open points
- pg_hba ordering (user lines vs CNPG's own replication/operator/local lines)
  is verified in the CNPG source/docs for cluster chart 0.9.0 / operator
  1.31.0 in step 5c, before any pg_hba line is written.
- Watch on the first live sync: ArgoCD sometimes reports a StatefulSet with
  volumeClaimTemplates as OutOfSync (fields the API server adds). The vault
  chart's template sets apiVersion/kind on the claim, which avoids the usual
  cause; if it still happens, the fix is an ignoreDifferences entry.
- From 5c on, a sealed Vault after a VM boot makes the ExternalSecrets fail
  to refresh (the existing Kubernetes Secrets stay). How that shows in
  ArgoCD health (and whether root waits for it) is decided in 5c. → Decided in
  5c: `database` shows Degraded until unseal; vault-unseal.sh refreshes ESO.

### Step 5b - Did
- **scripts/vault-init.sh** (WSL laptop, idempotent): initialize (1 key share,
  threshold 1) -> unseal key + root token straight into
  security/secrets/vault-init.json (umask 077 / mode 600, never printed) ->
  unseal -> kv version 2 at `secret/` -> Kubernetes auth
  (`kubernetes_host=https://kubernetes.default.svc:443`, Vault's own
  ServiceAccount + CA do the TokenReview) -> policies from vault/policies/*.hcl
  -> one Kubernetes auth role per policy -> first data: the database login of
  each environment at `secret/gitops-galaxy/<env>/database` (username,
  password, dbname, host, port).
- **scripts/vault-unseal.sh** (after every VM boot): waits for vault-0,
  unseals with the key from the file, waits until Vault is active.
- **scripts/vault-lib.sh**: shared helpers (port-forward, seal status,
  unseal, wait for active, root token).
- **Policies (Git):** app-dev / app-staging / app-prod - read only on
  `secret/data/gitops-galaxy/<env>/*`; database - read only on the three
  `.../<env>/database` paths.
- **Roles:** role `<ns>` accepts only the ServiceAccount `eso-vault` in
  namespace `<ns>`, only tokens for the audience `vault`, gives only policy
  `<ns>` (+ Vault's built-in `default`), Vault token TTL 15 min.
- **ServiceAccount database/eso-vault** (database/eso-vault-serviceaccount.yaml,
  Application database): the identity the database namespace's SecretStore
  will use in 5c; already now it lets vault-status.sh prove a real
  Kubernetes login end to end.
- **scripts/demo/vault-status.sh** (review demo, ~15 s): ArgoCD + pod +
  volume; initialized / unsealed / active / raft / 2.2.2; kv-v2 + Kubernetes
  auth; policies in Vault = files in Git; roles; stored secrets (key names
  only); Vault's own capability answers per policy (staging cannot read
  prod, ...); real login with a 10-min token of database/eso-vault, read of
  its secret, refusal outside the policy; refusals for wrong namespace,
  wrong audience, wrong ServiceAccount.
- install-tools.sh: vault CLI 2.2.2 (SHA-256 from releases.hashicorp.com).
  .gitignore: `security/secrets/*.json` (the init file).
- validate.sh section 8: `vault policy fmt` check; the three scripts run
  against a local throw-away Vault server (pinned binary, Raft in a temp dir,
  127.0.0.1) and a fake kubectl: init, second run changes nothing, exact
  import of existing passwords, generation of a missing one, demo passes
  except the cluster-only login, no value or token in any output, sealed ->
  FAIL with hint -> vault-unseal.sh -> unsealed, both init-file guards.
  Mutation-tested: a wrong role audience and a widened policy both make it FAIL.

### Step 5b - Decisions
- **Existing passwords are imported, not replaced.** dev: database/galaxy-db-app
  (generated by CloudNativePG), staging/prod: database/galaxy-db-app-<env>
  (create-secrets.sh). When ESO later writes them back from Vault (5c),
  PostgreSQL's passwords stay the same, so nothing breaks during the switch.
  A missing one is generated (48 hex characters).
- **Secret values never on a command line.** The unseal key goes file -> jq ->
  pipe -> `curl --data @-`; passwords go Kubernetes Secret -> pipe ->
  `vault kv put ... password=-` (stdin); temporary tokens go through
  `token=-` / `jwt=-` (stdin). The root token is only in the VAULT_TOKEN
  variable of the running script. Checked offline: no value or token in any
  output (validate.sh section 8).
- **Port-forward, not the Ingress:** the unseal key and root token never
  cross the network as plain HTTP; kubectl's connection to the API is TLS.
- **Audience "vault" on every role:** a token made for the Kubernetes API
  (the default audience) cannot be replayed against Vault, and the other
  way round. The Vault plugin (auth-kubernetes v0.25.0 in Vault 2.2.2) warns
  when a role has no audience; ESO v2.15.0 supports
  `serviceAccountRef.audiences` (checked in its CRD).
- **Built-in "default" policy kept on login tokens:** it only lets a token look
  up / renew / revoke itself (and its cubbyhole). Removing it
  (`token_no_default_policy`) could break ESO's token checks for no gain.
- **Root token kept (in the gitignored file) instead of revoked:** the scripts
  and demos need admin access; a narrower admin policy is possible later but
  adds a second credential to manage. One unseal key share (threshold 1):
  one operator; with more people, 3 of 5 shares would be normal.
- **Test switch `VAULT_TEST_OUTSIDE_CLUSTER=1`** (set only by validate.sh):
  outside a pod there is no ServiceAccount CA, so the offline test adds
  `disable_local_ca_jwt=true`. The live run never sets it.

### Step 5b - Problem / Fix (offline)
- **Problem:** `.gitignore` did not cover the planned
  security/secrets/vault-init.json (only `*.env`). **Fix:**
  `security/secrets/*.json` added before any script writes the file.
- **Problem:** the HTTP init API names the key `keys_base64`; the CLI's JSON
  output calls it `unseal_keys_b64`. **Fix:** checked in Vault's
  api/sys_init.go (v2.2.2); the scripts use the HTTP field name.
- **Problem:** offline, `vault write auth/kubernetes/config` failed: "open
  /var/run/secrets/kubernetes.io/serviceaccount/ca.crt: no such file".
  **Cause:** the plugin reads the local CA when Vault runs in a pod; on the
  laptop there is none. **Fix:** the test-only switch above.

### Step 5c - Did
- **database/vault-secrets.yaml** (new, shipped by the Application
  `database`): SecretStore `vault` (namespaced) and three ExternalSecrets
  `galaxy-db-role-app-{dev,staging,prod}`. Each reads
  `secret/gitops-galaxy/<env>/database` (keys username, password, dbname,
  host, port) and writes a Secret of the same name, type
  `kubernetes.io/basic-auth`, label `cnpg.io/reload: "true"`.
- **database/cluster-values.yaml:** managed roles `app_dev`, `app_staging`,
  `app_prod` (ensure present, login, no superuser/createdb/createrole,
  passwordSecret = the ESO Secret); `initdb.secret.name:
  galaxy-db-role-app-dev`; two pg_hba lines:
  `host sameuser app_dev,app_staging,app_prod all scram-sha-256` and
  `host all app_dev,app_staging,app_prod all reject`.
- **Sync waves inside `database`:** ServiceAccount eso-vault + SecretStore
  -2, ExternalSecrets -1, chart objects (Cluster, Database) 0, test Job
  PostSync.
- **argocd/projects/platform.yaml:** `external-secrets.io` SecretStore and
  ExternalSecret added to the namespace whitelist (nothing else).
- **database/test-job.yaml:** reads `galaxy-db-role-app-dev`.
- **scripts/create-secrets.sh:** no longer creates database passwords.
- **scripts/vault-init.sh:** import order per environment: ESO Secret
  `galaxy-db-role-app-<env>` first, then the pre-5c names; new step 8 asks
  ESO to read Vault at once.
- **scripts/vault-lib.sh `eso_refresh`**, called by vault-init.sh and
  vault-unseal.sh: annotates every SecretStore (`force-sync=<time>`), waits
  until Ready (max 30 s), then annotates the ExternalSecrets.
- **scripts/deploy-all.sh:** 8 steps; vault-init.sh runs after `vault` and
  `external-secrets` are Healthy and before `database` is awaited; if the
  first `database` sync already failed, one new sync is requested.
- **scripts/demo/db-secrets.sh** (new, read-only, ~15 s): SecretStore Ready,
  ExternalSecrets SecretSynced, Secrets basic-auth/owned/labelled, managed
  roles reconciled with the current Secret version, role attributes,
  pg_hba_file_rules order, logins (own DB OK, staging→prod and prod→staging
  refused by pg_hba), CONNECT privilege false.
- **scripts/validate.sh:** ESO CRD schemas from the pinned chart (strict) for
  vault-secrets.yaml; platform fence incl. vault-secrets.yaml; new section 9
  (consistency check across Cluster render, ESO objects, vault-init.sh and the
  Vault policy; pg_hba first-match simulation with the operator's own
  template; self-tests of both); section 8 fake kubectl covers the new import
  order and eso_refresh; `--live` also runs db-secrets.sh.

### Step 5c - Decisions
- **New Secret names (`galaxy-db-role-app-<env>`), old ones retired by hand.**
  ESO v2.15.0 with creationPolicy Owner silently adopts and overwrites an
  existing Secret that has no controller owner (pkg/controllers/
  externalsecret/externalsecret_controller.go, applyOwnership), and fails on
  one owned by another controller (galaxy-db-app is owned by the Cluster).
  New names avoid both: the old Secrets stay untouched until the new path is
  proven, so a `git revert` is a complete rollback until then.
- **creationPolicy Owner + deletionPolicy Retain, refreshInterval 1m.**
  A provider error (Vault sealed, unreachable, login refused) marks the
  ExternalSecret failed and returns BEFORE any write, so the Secret is never
  emptied or deleted. Retain additionally keeps the Secret if the Vault path
  ever answers with no data (Delete would remove it). Owner gives an
  ownerReference: a Secret edited or deleted by hand is restored at once.
  Owner also means deleting the ExternalSecret (e.g. removing it from Git)
  deletes its Secret; PostgreSQL then keeps the role's last password and the
  operator reports the role in `cannotReconcile`.
- **Always a `target.template`.** Without one, ESO copies the ExternalSecret's
  labels AND annotations onto the Secret (externalsecret_controller_template.go,
  setMetadata) - including ArgoCD's tracking annotation, so ArgoCD would
  treat the Secret as its own resource.
- **`initdb.secret` = the managed role's Secret.** The operator keeps the
  initdb owner's password in line with the bootstrap Secret
  (internal/management/controller/instance_controller.go, reconcileUser)
  AND a managed role's password in line with its passwordSecret
  (internal/management/controller/roles/runnable.go, getPassword). Two
  different Secrets for app_dev would overwrite each other. With
  `initdb.secret` set, the operator stops generating `galaxy-db-app`
  (api/v1/cluster_funcs.go, ShouldInitDBCreateApplicationSecret). Changing
  bootstrap on a running cluster is accepted (the webhook's
  validateClusterChanges has no bootstrap check) and only read at creation.
- **pg_hba order verified in the source**, CloudNativePG v1.31.0
  pkg/postgres/configuration.go (hbaTemplateString):
  lines 98-107 `# FIXED RULES` (`local all cnpg_metrics_exporter peer`,
  `local all all peer map=local`, `hostssl ... streaming_replica ... cert`,
  `hostssl all cnpg_pooler_pgbouncer all cert`), line 111
  `# USER-DEFINED RULES` (the cluster's `postgresql.pg_hba`, line 114),
  line 128 `host all all all scram-sha-256` (default). PostgreSQL takes the
  first matching line, so the operator's own access is decided before the
  project lines. The two project lines name only the three app roles, so
  every other role still reaches the default line.
- **Second barrier: CONNECT.** Operator 1.31 revokes CONNECT from PUBLIC on
  the initdb database and every Database-resource database at creation
  (docs: declarative_database_management.md, "Default for new databases";
  code: pkg/management/postgres/metrics_exporter_role.go,
  RestrictDatabaseConnect). The cluster was created with 1.31.0, so the
  roles can connect only to the database they own. The Database resource's
  `spec.permissions` could set this explicitly, but cluster chart 0.9.0
  does not render that field; db-secrets.sh checks it live with
  has_database_privilege instead.
- **ESO objects in the `database` Application, not a new one:** only inside
  one Application can sync waves guarantee "Secrets exist before the Cluster
  is applied".
- **Health: ArgoCD's built-in checks** for ExternalSecret and SecretStore
  (Ready True → Healthy, False → Degraded) - no custom Lua. Consequence:
  while Vault is sealed, `database` is Degraded (PostgreSQL keeps running);
  vault-unseal.sh makes it Healthy again.
- **ESO refresh after unseal:** ESO v2.15.0's "flood gate" (flag
  `enable-flood-gate`, default true) skips ExternalSecrets while the store is
  not Ready, and both controllers retry errors with a growing pause (up to
  about 16 min). An annotation change is a new event and is handled at once,
  so vault-unseal.sh/vault-init.sh annotate the stores, then the
  ExternalSecrets (eso_refresh).
- **db-secrets.sh runs psql inside the PostgreSQL pod over TCP to
  127.0.0.1**: the same `host` pg_hba lines apply as for any pod (address
  `all`), and no extra pod is needed. The Service path is covered by the
  test Job. The password goes Secret → `base64 -d` → pipe →
  `kubectl exec -i` stdin → PGPASSWORD inside the pod.

### Step 5c - Problem / Fix (offline)
- **Problem:** the validate.sh patch failed with "unterminated string": the
  inner `PY` heredoc lines ended the outer heredoc. **Fix:** a different
  outer delimiter.
- **Problem:** a fence mutation test first "passed" with a Python KeyError
  (the mutation removed only the `kind:` line). **Fix:** the mutation
  removes the whole list entry; the fence then reports the three
  ExternalSecrets as "kind not in namespaceResourceWhitelist".
- **Problem:** pg_hba could not be checked offline against a running
  PostgreSQL. **Fix:** validate.sh downloads configuration.go at the
  operator's image tag (1.31.0, read from the rendered operator chart),
  builds pg_hba.conf from the operator's own template plus the rendered
  lines, and evaluates 14 connections first-match; it stops if the template
  changes shape.

### Step 5c - Problem / Fix (live)
- **Problem:** the byte compare of old and new password Secrets showed
  staging/prod as DIFFERENT. **Cause:** the old create-secrets.sh wrote
  `openssl rand -hex 24` output with its trailing newline (`--from-file`);
  vault-init.sh's `$(...)` dropped the newline on import. CloudNativePG
  trims whitespace from a role password (`TrimSpace`), so PostgreSQL never
  had the newline - the passwords were equal all along. **Fix:** none needed;
  the code that wrote the newline is gone (5c), and the compare without the
  newline showed SAME.

### Step 5d - Did
- **Starting point (read before the change):** the app-dev backend had NO
  database connection - no Secret, no environment variables, no driver in
  app/backend/requirements.txt (the app has no database code). The
  namespaces app-staging / app-prod already existed (cluster-base) with Pod
  Security restricted, ResourceQuota and LimitRange like app-dev. App Ingress
  hosts come from the chart (only app-dev existed). The gitops-galaxy
  AppProject already listed all three destinations.
- **Chart:** new `database` values block (off by default) and
  templates/database-login.yaml: ServiceAccount eso-vault + SecretStore
  `vault` (wave -2), ExternalSecret `gitops-galaxy-db-<env>` (wave -1).
  The backend gets PGHOST/PGPORT/PGDATABASE/PGUSER from the Secret
  (secretKeyRef), the password only as a mounted file
  (`DATABASE_PASSWORD_FILE=/var/run/secrets/database/password`, mode 0440,
  pod fsGroup 10001).
- **values-staging.yaml / values-prod.yaml** (new), **values-dev.yaml**
  (database block): replicas, HPA, resources (prod bigger), Ingress host,
  environment, DB Secret name, Vault role, Vault path.
  **values-staging-images.yaml / values-prod-images.yaml** (new): 1.0.11,
  the version app-dev ran; written only by Jenkins from 5e.
- **argocd/apps/app-staging.yaml, app-prod.yaml** (new): copies of app-dev
  (same sync policy, ignoreDifferences, spec.info names).
- **AppProject gitops-galaxy:** + ServiceAccount, SecretStore, ExternalSecret.
- **ArgoCD RBAC:** role image-updater get+update only on
  `gitops-galaxy/app-dev` (was `gitops-galaxy/*`); argocd-rbac.sh 61 → 72
  cases (developer/ci on app-staging/app-prod, image-updater denied there).
- **scripts/demo/envs-status.sh** (new, read-only, about 30 s).
- **deploy-all.sh / argocd-status.sh:** app-staging, app-prod added;
  deploy-all's one-shot re-sync after vault-init.sh covers all Applications
  that read Vault.
- **validate.sh:** section 2 renders all three environments (+ helm-demo has
  no ESO objects); section 4 kubeconform of the renders with the ESO CRD
  schemas, Pod Security check of the renders; section 5 fences per
  environment; new section 10 (consistency, quota worst case, Image Updater
  scope, 5 mutation self-tests); `--live` runs envs-status.sh.

### Step 5d - Decisions
- **ESO objects inside the chart** (switched on per environment), not plain
  manifests: one template instead of three copies, rendered and checked per
  environment like the rest of the release, owned by the same Application,
  so sync waves order them before the Deployment. helm-demo and the ci/
  examples keep `database.enabled: false` (no Vault role there).
- **Rotation without restart: the password is a mounted file.** Kubernetes
  updates a mounted Secret volume in a running pod (kubelet sync, about
  1 min; whole folder, never subPath); a client that reads
  DATABASE_PASSWORD_FILE on each connect gets the new password with no
  restart and no extra component. Rejected: Reloader (another controller,
  image, ClusterRole and quota for one feature); ESO has no restart feature;
  a checksum annotation cannot see a Secret made at runtime. Trade-off: a
  client that caches the password at start would still need a restart; the
  non-secret settings (PG* variables) change only with a new pod. The
  password is not in the environment at all (environment variables are
  fixed at start and visible in /proc/<pid>/environ).
- **Only the five keys a PostgreSQL client needs** (username, password,
  dbname, host, port), same ESO settings as 5c (Owner, Retain, template,
  1m).
- **Secret name gitops-galaxy-db-<env>**: the environment is visible in the
  name; new name in every namespace, so ESO never adopts an existing Secret.
- **Sizes** (validate.sh section 10 computes them from the renders):

  | namespace | normal (pods, requests, limits) | worst case: HPA max + 1 surge pod per Deployment + hook Job | quota |
  |---|---|---|---|
  | app-dev | 3, 300m/384Mi, 1500m/768Mi | 7, 650m/832Mi, 3200m/1664Mi | 12, 1500m/2Gi, 5/3Gi |
  | app-staging | 3, 300m/384Mi, 1500m/768Mi | 7, 650m/832Mi, 3200m/1664Mi | same |
  | app-prod | 4, 500m/640Mi, 2000m/1280Mi | 9, 1000m/1280Mi, 4200m/2560Mi | same |
  | **sum** | 10, 1100m/1408Mi, 5000m/2816Mi | 23, 2300m/2944Mi, 10600m/5888Mi | |

  The node has 16 vCPU / 128 GB; requests are what the scheduler reserves.
  The quotas count no ESO object (no object-count limits), so nothing else
  needed changing.
- **Image Updater scope:** its ImageUpdater object already names only app-dev
  and writes only values-dev-images.yaml (unchanged). The ArgoCD account
  "image-updater" (unused by v1.x, which works through the Kubernetes API)
  is narrowed to app-dev anyway, so the policy says the same.
- **Sealed Vault:** each app namespace behaves like database in 5c - the
  SecretStore and ExternalSecret are not Ready, the Application shows
  Degraded, the pods keep running and the Secret is untouched (a restarted
  pod mounts the same Secret). eso_refresh (vault-unseal.sh) loops over every
  namespace that has a SecretStore, so app-dev/staging/prod are refreshed
  too. With ApplyOutOfSyncOnly, a sync while sealed applies only changed
  objects, so a new image is still rolled out; the Application stays
  Degraded until unseal (expected from the sync options, not yet tested live).

### Step 5d - Problem / Fix (offline)
- **Problem:** section 2's plain kubeconform cannot check the new ESO kinds
  (no schema in the default catalog). **Fix:** `-skip SecretStore,ExternalSecret`
  there; section 4 checks the same renders strictly with the schemas from the
  pinned ESO chart's CRDs.
- **Problem:** a first draft of the policy self-test appended a line to the
  REAL vault/policies/app-staging.hcl and restored it afterwards - an
  interrupted run would have left a widened policy in Git. **Fix:** the
  check reads the policies from POLICY_DIR; the self-test uses a copy in
  $TMP.

### Step 5d - Problem / Fix (live)
- **Problem:** the first availability loop ran in the same terminal BEFORE
  the push, so it did not cover the app-dev sync. **Fix:** none needed in
  code; the loop was repeated in a second terminal during the sealed-Vault
  test (app-prod, 360 x HTTP 200).
- **Problem:** scripts/demo/envs-status.sh stopped in the middle, without a
  summary, while the Secret gitops-galaxy-db-<env> did not exist yet
  ("Error from server (NotFound)"): under `set -euo pipefail` the line
  `kubectl get secret ... | base64 -d | sha256sum` ended the script.
  **Fix (step 5e):** every lookup in the demos records a FAIL and goes on
  (see Step 5e Problem / Fix).

### Step 5e - Did
- **Promotion dev -> staging -> prod in the Jenkinsfile**, two new stages
  after "Record in Git": "Promote to staging" and "Promote to prod" (helper
  `promote(target)`). Each runs: gate (the live source Application runs the
  version, Synced + Healthy: `ci/argocd.sh running`) -> Git commit of both
  tags in values-<env>-images.yaml + spec.info "PROMOTING" (`ci/gitops.sh
  promote`) -> refresh root -> ArgoCD sync of app-<env> as user ci and wait
  (`ci/argocd.sh deploy`, unchanged) -> health check through that
  environment's Ingress (`scripts/smoke-test.sh`, unchanged, Host
  app-<env>.APP_DOMAIN) -> spec.info "SUCCESS: X live on <env> (promoted from
  <source>)".
- **Rollback per environment** (each stage's `post { failure }`,
  `rollbackPromotion(target)`): one plain commit of the previous tags
  (`ci/gitops.sh restore`), deploy, health check of the previous version,
  spec.info "FAILED: X on <env> - rolled back to <previous>". A failed stage
  skips the next one, so a staging failure never reaches prod.
- **ci/gitops.sh**: `--env dev|staging|prod` (files of that environment),
  `images [env]`, `promote`, `restore`; `record --env` for spec.info of
  app-staging/app-prod. dev commands (record, rollback, wait-images) work as
  before.
- **ci/argocd.sh running <app> <version> [sec]**: the gate; waits (default
  180 s) until the app is Synced, Healthy, no operation Running and the pods
  run only that version; a wrong version fails at once (first version was a
  single read - see Step 5e Problem / Fix (live), build #38).
- **Job parameters** (manifests/cicd/jenkins-casc.yaml, Job DSL):
  PROMOTE_TO_PROD (default true), PROMOTE_VERSION (default empty),
  DEMO_FAIL_STAGING (default false); DEMO_BROKEN unchanged.
- **Slack** (ci/notify.sh): new statuses PROMOTE_ROLLED_BACK,
  PROMOTE_BLOCKED, PROMOTE_ROLLBACK_FAILED with the failed stage in the title
  (NOTIFY_STAGE) and a "DEMO (DEMO_FAIL_STAGING)" prefix for the demo
  (NOTIFY_DEMO). The SUCCESS text lists where the version runs.
- **Demos**: scripts/demo/jenkins-promote.sh (normal / --no-prod / --version),
  scripts/demo/jenkins-promote-fail.sh (staging failure, full build or
  --version); helpers env_versions, git_env_versions, app_info,
  wait_env_result, show_environments in image-lib.sh. jenkins-status.sh
  checks the four parameters; jenkins-run.sh timeout 20 min (the build now
  also promotes).
- **validate.sh section 11** (8 checks): promote/restore against a throw-away
  bare repository; the loop guard rule (Groovy, cut from the Jenkinsfile) on
  the REAL promotion commits; parameter/host names; the status demos reach
  their summary when every lookup fails; 4 self-tests (mutations).

### Step 5e - Decisions
- **Gate in two places.** Live (`argocd.sh running`: the source app runs the
  version, waiting for a rollout to settle) and Git (`gitops.sh promote`, checked again on every push
  attempt against the newest main): both tags of the source file are the
  version AND app-<source> "Pipeline result" says the pipeline checked it
  there ("SUCCESS: X live..." or "... rolled back to X" - a rollback also
  deploys and health-checks the version it goes back to). Staging's source is
  dev, prod's source is staging; `--env dev` is refused (dev belongs to the
  Image Updater).
- **Only Jenkins writes staging/prod.** Every promotion commit is by
  jenkins-gitops-galaxy with [skip ci] in the title, so the loop guard skips
  it twice over (bot author, and [skip ci] even for a person's name);
  validate.sh proves it on the commits the real script makes.
- **Rollback = the previous tags, one commit.** The previous version comes
  from the promote commit's parent (printed by `promote`). `restore` refuses
  unless the environment still has the failed version, so it never
  overwrites someone else's change. No ignoreTags, no wait for the Image
  Updater: it does not watch staging/prod. If the environment ran the version
  already before the build, there is nothing earlier to go back to: the
  result is recorded and Slack says "rollback failed - manual action".
- **A version that failed staging/prod is NOT added to the dev ignoreTags.**
  Adding it would make the Image Updater move dev back to the next lower
  version, although that version passed every dev check; a staging/prod
  failure can come from that environment (its config, quota, database or an
  outage) and not from the version. Without it: dev keeps the version (for
  debugging), the gate still keeps it out of prod (staging's result is
  FAILED), a fix is a new version (next-version.sh never reuses a tag), and
  PROMOTE_VERSION can retry the same version once the environment is fixed.
  Trade-off: dev keeps running a version that failed later; the Slack
  message and app-staging spec.info say so.
- **PROMOTE_VERSION: yes.** No build, no publish, no dev deploy: only the
  promotion stages. Allowed only for X.Y.Z that Docker Hub has for both
  images and that values-dev-images.yaml has on main (checked in Prepare);
  the live gate and the dev result are checked again in "Promote to
  staging". Use: finish a PROMOTE_TO_PROD=false run later, retry after an
  environment problem, and a 3-5 min failure demo instead of 9-12 min.
- **PROMOTE_TO_PROD=false** stops after staging (stage "Promote to prod"
  skipped with a log line); prod keeps its version and spec.info.
- **Staging-failure demo, honest trigger.** DEMO_FAIL_STAGING=true changes
  ONLY the text the staging health check expects ("Frontend
  X.Y.Z-DEMO-WRONG"); the version really runs on staging and the requests
  really go through its Ingress. The log line, the build name, the build
  description and the Slack title say DEMO. The rollback's own health check
  uses the real version. The build ends FAILURE.
- **Recording a result is not a deploy failure.** As for dev: a failed
  spec.info commit makes the build UNSTABLE; the next environment is then
  NOT promoted (its gate needs the recorded SUCCESS).
- **Jenkinsfile loaded per build; parameters need a restart.** The JCasC
  ConfigMap changes with the push; Jenkins reads it only at start. Until the
  restart, params.PROMOTE_TO_PROD is null and the pipeline treats it as true.
- **Timing** (from the build log): a normal dev build 5-8 min, a dev
  rollback 6-9 min; each promotion adds about 1.5-2 min (pod rollout, the
  HPA's first metrics, 6+ health-check requests, spec.info wait).

### Step 5e - Problem / Fix (live)
- **Problem (build #38, first live run):** the dev part was perfect (1.0.13
  published, Image Updater commit 95e2ed4 at 252 s, app-dev on 1.0.13 at
  295 s, smoke test PASS, spec.info 8506786 "SUCCESS: 1.0.13 live", done at
  343 s). At 348 s "Promote to staging" failed: "gate: app-dev does not run
  1.0.13 (live, Synced + Healthy)". Right after the build app-dev showed
  Synced/Progressing for ~10 s, then Healthy. Cause: `argocd.sh running` read
  the app ONCE. Right after a rollout the frontend HPA has no metrics yet and
  ArgoCD reports the app Progressing (up to ~2 min, known from Group 4 - why
  the demos use wait_synced_healthy), and the Record-in-Git commit had just
  changed the Application. The failure message did not say which state it saw.
  **Evidence kept:** a failed gate promotes nothing - no commit, staging and
  prod stayed 1.0.11, Slack/description "Nothing to roll back", build FAILURE;
  the polling build #39 for the bot commits was NOT_BUILT.
  **Fix:** `running <app> <version> [180]` polls every 5 s until Synced +
  Healthy + no operation Running + only <version>; prints the state every
  ~15 s; on timeout the verdict has the exact last state (sync, health,
  operation, images, every not-Healthy resource with its health message). A
  wrong version fails at once: Synced, no operation running and <version> not
  among the images means the cluster already matches Git and Git does not
  have it (during a rollout <version> is among the images, and OutOfSync
  means Git may still bring it - both wait). The verdict is written to
  STATE_FILE; the Jenkinsfile puts it into the failure reason, so the build
  description and Slack say why. validate.sh tests it with a fake argocd
  (Progressing -> Healthy passes, rollout waits, wrong version fails in 1
  read, stays Progressing fails at the timeout with the state); self-test: a
  single-shot gate fails the test with exactly the #38 message.
  **Verified live (build #41):** the staging gate passed after 1 s, the prod
  gate waited 63 s for app-staging to settle after its rollout, then passed.
- **Other single reads in the promotion path, checked:** `deploy` (also used
  by the restore) and `wait-info` already poll; deploy's PASS needs the
  Deployments Healthy, not the app health, so the HPA does not block it. The
  Git gate in `gitops.sh promote` reads main after this build's own record
  commit was pushed (no race). The demos' "After" checks waited only 60 s for
  Synced/Healthy - now 150 s (jenkins-promote.sh, jenkins-promote-fail.sh).
- **Problem (cosmetic):** the demos' progress output showed many ">>>" lines
  twice, once with a trailing "'" - the "set -x" trace line `+ echo '>>> ...'`
  of the sh steps. **Fix:** follow_build drops trace lines ("+ ", "++ ").

### Step 5e - Problem / Fix (offline)
- **Problem (from 5d live):** envs-status.sh stopped without a summary when
  a Secret was missing (`set -euo pipefail` + `kubectl ... | base64 -d`).
  **Fix:** every lookup in envs-status.sh, db-secrets.sh (incl. login()),
  db-status.sh and image-updater-status.sh has a fallback (`2>/dev/null ||
  <value>`, null-safe jq, `|| true`) and records a FAIL; the poll loops
  honour DEMO_SYNC_WAIT. **Test:** validate.sh runs the five read-only demos
  with kubectl/vault/argocd/curl/crane that always fail: each ends with exit
  1 and "RESULT: FAIL". Self-test: the old line in a copy of envs-status.sh
  stops before the summary.
- **Problem:** the first fail-all run also started argocd-status.sh, which
  waits 60 s per Application - it hung. **Fix:** that demo and
  jenkins-status.sh are not part of the offline test.
- **Problem:** image-updater-status.sh still aborted with failing tools: jq
  "Cannot iterate over null" and a grep|cut pipeline. **Fix:** `// {}`,
  `[]?` in jq and `|| value` fallbacks.
- **Problem:** the promote test's `git revert` in the throw-away repository
  used the global Git identity (a real name in a test commit). **Fix:** every
  test commit sets `-c user.name=test -c user.email=test@test`.

### Step 5f - Did
- `scripts/demo/secret-rotation.sh [dev|staging|prod] [--yes] [--no-force]`
  (default staging; prod is refused without `--yes`). It rotates one
  environment's database password by writing to Vault ONLY and shows the
  whole chain on the live cluster:
  1. **Before:** SHA-256 hashes (first 12 characters, never values) of the
     password in Vault `secret/gitops-galaxy/<env>/database`, in
     `database/galaxy-db-role-app-<env>`, in `app-<env>/gitops-galaxy-db-<env>`
     and of the password FILE inside every backend pod; all must be equal
     and the operator must be on the current Secret version, else nothing is
     rotated. The current password logs in. Pods and the other two
     environments' hashes are recorded.
  2. **Rotate:** `openssl rand -hex 24 | vault kv patch -mount=secret
     gitops-galaxy/<env>/database password=-` (root token from
     vault-init.json through vault-lib.sh), then a `force-sync` annotation
     on exactly the two ExternalSecrets of that environment. With
     `--no-force` it waits for ESO's own refreshInterval (1m) instead.
  3. **The chain**, polled every 3 s (max 150 s, 210 s with --no-force),
     each step with its time after the Vault write: both Secrets change (new
     resourceVersion, hash = Vault), CloudNativePG
     `managedRolesStatus.passwordStatus.app_<env>.resourceVersion` = the new
     Secret resourceVersion (ALTER ROLE done), the file inside the RUNNING
     backend pod(s) changes (kubelet sync); the ExternalSecrets' refreshTime
     before -> after.
  4. **After:** the NEW password (piped from the Secret) logs in, the OLD
     one is refused ("password authentication failed").
  5. **Nothing else changed:** backend pods of all environments and the
     PostgreSQL pod have the same UID and restartCount; the other
     environments' hashes (Vault + both Secrets) are unchanged.
  A "Measured" line repeats the times at the end.
- `scripts/demo/lib.sh`: `finish` compares the run time with
  `DEMO_TARGET_SECONDS` (default 60); secret-rotation.sh sets 180.
- `scripts/validate.sh` section 12 (the header now also lists sections 11
  and 12): the demo against a throw-away Vault (the pinned CLI in dev mode,
  in memory, 127.0.0.1) and a fake kubectl that keeps a small cluster state
  in files - "ESO" copies Vault into the Secret on the annotation (new
  resourceVersion, in `database` also the role password and passwordStatus),
  the pod file follows its Secret only on the 3rd read ("kubelet" delay),
  the psql login compares the stdin password with the role's. Both fakes log
  every command line. Checks: prod without --yes and an unknown argument
  are refused before any kubectl/vault command; staging and `prod --yes`
  rotate with RESULT PASS, a new 48-character password, the other
  environments unchanged, the old password refused; no password or root
  token in the output or on any command line; the new password reached
  Vault through `password=-`. Self-test: a copy that passes the password as
  `password="$(openssl rand -hex 24)"` must fail that check.
- No manifest, chart value or Application changed in 5f.

### Step 5f - Decisions
- **Vault is the only place written.** The demo never edits a Kubernetes
  Secret: the point is that ESO, the operator and the kubelet carry the
  change. `kv patch` (not `kv put`) changes only the key `password`;
  username, dbname, host and port stay.
- **The new password is never held by the script:** openssl -> pipe ->
  `password=-` (stdin). The new-password login reads it from the Secret
  into a pipe (as db-secrets.sh does).
- **The old password** must be kept to prove that it is refused - a hash
  cannot log in. It is kept in one shell variable of the script: not
  exported (child processes do not get it), given to psql through stdin by
  `printf` (a bash builtin, so no process has it as an argument), `unset`
  right after the test, never written to a file.
- **Only the first 12 characters of a SHA-256 hash are shown.** The rotated
  passwords are 48 random hex characters (as in vault-init.sh), so the hash
  gives nothing usable.
- **Force-sync on exactly two ExternalSecrets, not eso_refresh:**
  eso_refresh annotates every SecretStore and ExternalSecret of every
  namespace - in `database` that would also re-read dev and prod. Touching
  only the rotated environment keeps "the others are unchanged" a real
  check. `--no-force` shows the path without help (refreshInterval 1m,
  database/vault-secrets.yaml and the chart value database.refreshInterval).
- **Proof that PostgreSQL applied it:** passwordStatus.resourceVersion =
  the new Secret resourceVersion (the operator's own record, as in
  db-secrets.sh) plus the real logins: new works, old refused.
- **Proof of "no restart":** UID + restartCount of the backend pods of all
  three environments and of the PostgreSQL pod, before and after. The
  frontend pods are left out: they have no database login, and the HPA may
  add or remove them at any time.
- **Start state must be consistent** (Vault = Secrets = files, operator on
  the current Secret), else the demo stops before rotating: a half-finished
  earlier rotation would make the measured times wrong.
- **Time target 180 s, not 60 s:** the kubelet updates a Secret volume on
  its own sync (about 60-90 s) and this cannot be forced. The header says so
  and the measured times go into the checklist below.
- **Review: staging with force-sync** (decided after the live runs). It was
  the fastest run (48 s; dev 74 s, staging --no-force 81 s). The ESO and
  operator steps take 1-6 s with force-sync; the kubelet sync of the file in
  the pod (39-72 s measured) is the main variable.
- **prod is refused without `--yes`**, checked before any tool or cluster is
  contacted. A refused run changes nothing.
- **Going back:** a rotation is always forward; running the demo again
  rotates again. kv v2 keeps the previous version in Vault's history
  (`vault kv rollback -version=N` would bring it back through the same
  chain); PostgreSQL refuses it after the rotation, so it is only a record.
  The app itself never opens a database connection (no database code); the
  file in the pod proves what a client in the backend would read.

### Step 5f - Problem / Fix (offline)
- **Problem:** not known whether `vault kv patch` accepts `password=-`
  (stdin) and keeps the other keys. **Fix:** checked on a throw-away
  dev-mode Vault 2.2.2 (48 characters stored, no newline, username kept,
  version 1 -> 2); validate.sh section 12 now checks it on every run.

## Group 6 - Documentation and review preparation

### Step 6a - Did
- README.md (repo root) written for the reviewer: overview with the pinned
  versions, architecture (Mermaid), repository layout, requirement table
  (wording and order of the task description, with the demo per
  requirement), setup from zero, after every VM boot, daily operations,
  security notes, validation, troubleshooting (from this log).
- A private review checklist (T-30 checklist, timed demo order, fallbacks,
  Q&A, reset) was written and is kept outside the repository; it is not part
  of the deliverables. The decisions below are the ones it follows.
- scripts/validate.sh section 13: every repository path and script named in
  README.md must exist; self-test with a copy that names a missing script.
  (It first also checked the private checklist while that was in the
  repository.)

### Step 6a - Decisions
- **Every promotion in the review promotes a version that a pipeline build
  recorded as passed on dev** (see Step 6a Problem / Fix). Order:
  1. Minutes 0-9, no build running: the demos that change app-*:
     secret-rotation.sh (first: it checks that no pod of any environment is
     replaced), argocd-drift.sh, argocd-prune-last.sh --push, and the Image
     Updater demos (dev on P).
  2. Three builds one after the other in the second terminal:
     - jenkins-run.sh --commit: N = P + 1, promoted to all three;
     - jenkins-promote-fail.sh without --version: a full build of M, which
       passes dev; staging fails as DEMO and is restored; prod untouched;
     - jenkins-rollback.sh: B is broken, dev goes back to M, and "Promote to
       staging" is skipped.
- **While a build runs, the first terminal shows only demos that do not
  touch app-dev/staging/prod:** Helm (helm-demo), database, RBAC, Vault/ESO
  (read-only) and the Q&A.
- **Timing:** minutes use the middle of each script's own estimate
  (jenkins-run.sh 9-12, jenkins-promote-fail.sh 9-12, jenkins-rollback.sh
  6-9 min): 40 min. With the upper estimates it is about 45 min. Rule: if
  build 1 ends after minute 21, skip the live promotion failure (show build
  #45) and go to the rollback, which also shows that a failed version is not
  promoted.
- **Reset after the review order:** `jenkins-promote.sh --version M`. The
  gate accepts M because the rollback recorded "rolled back to M".

### Step 6a - Problem / Fix (offline)
- **Problem (found in review of the first version of the private review
  checklist):** the order used
  `jenkins-promote-fail.sh --version P` right after image-updater-patch.sh.
  That would fail at the wrong place.
  - Prepare (Jenkinsfile, checkPromoteVersion) compares only the tags:
    `v != env.PREVIOUS_VERSION`, so P passes.
  - The live gate (`ci/argocd.sh running`) passes too: dev runs P.
  - `ci/gitops.sh gate_promote` refuses P, because app-dev's "Pipeline
    result" still says the previous build's version, and the Image Updater
    never writes spec.info:
    `if [[ "$result" != "SUCCESS: $P_VERSION live"* && "$result" != *" rolled back to $P_VERSION" ]]`.
  - The build would end FAILURE with nothing promoted, not with the staging
    DEMO failure.

  **Fix:** the review order promotes only versions a build just passed on dev:
  the full-build jenkins-promote-fail.sh, no `--version`. The README states
  the rule (Daily operations, Troubleshooting).
- **Problem:** README.md, the private review checklist (then still in the
  repository) and this log named
  the task description and review criteria by their paths in the local task
  folder. That folder is gitignored (local only), so a reviewer
  who clones the repository does not have them, and section 13 did not
  notice (it skipped gitignored paths). **Fix:** the documents say "the task
  description" / "the review criteria" without a path. Section 13 now counts
  a gitignored path as missing, except security/secrets/secrets.env and
  security/secrets/vault-init.json: the documents name those on purpose as
  files the reader creates. The self-test also names a gitignored file.
- **Problem:** the ArgoCD values said the ApplicationSet controller "generates
  the staging/prod Applications later"; staging and prod are plain
  Application files. **Fix:** the comment now says it is unused and harmless
  (no ApplicationSet objects exist).

## Review runbook notes
Collected for the final README.
- **After every VM boot: `bash scripts/vault-unseal.sh` (WSL laptop).** Vault
  starts sealed after every restart; the apps keep their last Secrets, but
  nothing new or rotated reaches them until Vault is unsealed. (From step 5b.)
- **Keep a second copy of security/secrets/vault-init.json** (e.g. a password
  manager). It holds the only unseal key; without it Vault's data is lost.
- Demo order for secrets: `bash scripts/demo/vault-status.sh` first - it
  FAILs with the hint if Vault is sealed.
- While Vault is sealed the Application `database` is Degraded (its
  ExternalSecrets cannot refresh; PostgreSQL and its Secrets are fine).
  vault-unseal.sh asks ESO to refresh at once, so it is Healthy again within
  about a minute. (From step 5c.)
- Database secrets demo: `bash scripts/demo/db-secrets.sh`.
- Environments demo: `bash scripts/demo/envs-status.sh` (versions, ESO,
  each backend's own login, Vault isolation per namespace). (From step 5d.)
- Promotion demos (real builds): `bash scripts/demo/jenkins-promote.sh`
  (9-12 min; `--version X.Y.Z` 3-5 min, `--no-prod`) and
  `bash scripts/demo/jenkins-promote-fail.sh` (staging failure, DEMO).
  After a change of the job parameters: restart Jenkins. (From step 5e.)
- Password rotation demo: `bash scripts/demo/secret-rotation.sh` (staging,
  about 2 min, CHANGES the staging database password; dev with `dev`; prod
  only with `prod --yes`). Run envs-status.sh before it: the start state must
  be consistent. (From step 5f.)

---

## Live-test checklist

Run in order. Mark each line when it has passed on the live cluster.

### Group 0
- [x] WSL: `bash scripts/install-tools.sh` → all four tools installed, PATH check all `OK`
- [x] WSL: `kubectl version` → client v1.37.4, server v1.37.x
- [x] WSL: namespaces + quotas applied, `kubectl get ns -l app.kubernetes.io/part-of=gitops-galaxy` lists 6 namespaces
- [x] WSL: `kubectl describe quota,limitrange -n app-dev` shows the numbers from quotas.yaml
- [x] WSL: a root pod is rejected in app-dev (Pod Security `restricted`)
- [x] WSL: storage applied, `kubectl get pv jenkins-home` → STATUS Available
- [x] WSL: `bash scripts/create-secrets.sh` → cicd Secrets created, argocd skipped (namespace comes in Group 2)

### Group 1
- [x] galaxy-vm: images zeek14/galaxy-{backend,frontend}:{0.9.0,1.0.0} built and pushed (public on Docker Hub) - proven by the demos pulling 0.9.0 and 1.0.0
- [x] WSL: `bash scripts/create-secrets.sh` → database/galaxy-db-app-staging and -prod created
- [x] WSL: `bash scripts/demo/helm-values-demo.sh` → RESULT: PASS (run once as warm-up, then timed) - 24 s (reset skipped), 43 s (with reset), 2026-12-12
- [x] WSL: `bash scripts/demo/helm-rollback.sh` → RESULT: PASS, history shows failed + "Rollback to N" - 37 s, diff = readiness path only, 2026-12-12
- [x] WSL: `bash scripts/demo/helm-test.sh` → RESULT: PASS (2026-12-12)
- [x] Not needed, see the Group 1 demos: http://helm-demo.192.168.0.122.nip.io/ - the page through the Ingress is checked by curl in helm-values-demo.sh / helm-rollback.sh (browser view not separately reported)
- [x] (after Group 2) WSL: `db-status.sh`, `db-test-job.sh`, `db-persistence.sh` → RESULT: PASS

### Group 2
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (offline)
- [x] WSL: `ARGOCD_DEVELOPER_PASSWORD` filled in security/secrets/secrets.env
- [x] WSL: `bash scripts/deploy-all.sh` → every Application Synced/Healthy (all 6 incl. root, 2026-12-12)
- [x] WSL: `kubectl get networkpolicy -n argocd` → none; `kubectl get pods -n argocd` → all Running
- [x] WSL: admin login with the initial password, `argocd repo list` → Successful
- [x] WSL: `bash scripts/demo/argocd-status.sh` (logged in as developer) → RESULT: PASS, `argocd app list` shows only app-dev
- [x] WSL: re-run argocd-status.sh after the fix (new check: developer sees only project gitops-galaxy)
- [x] WSL: argocd-status.sh right after a push → waits for the refresh, RESULT: PASS ("Revisions differ ... refresh ... 1 s app-dev revision 69414dc Synced", 2026-12-16)
- [x] WSL: `bash scripts/demo/argocd-rbac.sh` → RESULT: PASS
- [x] WSL: `bash scripts/demo/argocd-drift.sh` → RESULT: PASS, 23 s (first run: 1 FAIL, fixed - see Problem / Fix)
- [x] WSL: `bash scripts/demo/argocd-prune-last.sh --push` → RESULT: PASS (new CM 3 s, rollout 21 s, old CM pruned 22 s)
- [x] Browser: http://argocd.192.168.0.122.nip.io/ as developer shows only app-dev, Sync button refused ("permission denied: applications, sync, gitops-galaxy/app-dev, sub: developer", 2026-12-16)
- [x] WSL: `db-status.sh`, `db-test-job.sh`, `db-persistence.sh` → RESULT: PASS (from Group 1)
- [x] WSL: `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext` → no TLS prompt

### Group 3
- [x] WSL: `bash scripts/install-tools.sh` → crane v0.22.1 installed, PATH check `OK`
- [x] WSL: `IMAGE_UPDATER_GIT_USERNAME` / `IMAGE_UPDATER_GIT_TOKEN` (Gitea token, repository read+write) in secrets.env, `bash scripts/create-secrets.sh` → argocd/image-updater-git created
- [x] WSL: `bash scripts/install-argocd.sh` → account image-updater + RBAC applied (helm upgrade)
- [x] WSL: after the commit is pushed: Application image-updater deployed
- [x] WSL: after the AppProject fix, `status.summary.images` lists the images on every workload Application (not `<none>`)
- [x] WSL: Image Updater considers both images (`images_considered=2` in the log) - first run: 0, fixed by the AppProject change (see Problem / Fix)
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS
- [x] WSL: `bash scripts/demo/argocd-rbac.sh` → RESULT: PASS (28 cases incl. image-updater)
- [x] WSL: `bash scripts/demo/image-updater-status.sh` → RESULT: PASS
- [x] WSL: `bash scripts/demo/image-updater-patch.sh` → RESULT: PASS (66 s, 1.0.1 -> 1.0.2, commit by argocd-image-updater)
- [x] WSL: `bash scripts/demo/image-updater-ignore.sh` → every real check PASS (images_considered=2, images_updated=0, Git/cluster/page unchanged); the start check failed once (app-dev still Progressing ~70 s after the patch demo) - fixed: start checks now wait up to 60 s; one run got an empty page (curl blip) - fixed: page read retries 3x; runs 3 and 4 full PASS (34 s, 47 s)
- [x] Gitea: the updater's commit shows author argocd-image-updater, message with [skip ci]
- [x] Gitea: the helmvalues write-back keeps the header comment of values-dev-images.yaml
- [x] Not needed, see Group 4: the start-check wait (wait_synced_healthy) and the page-read retries are exercised by every later demo run (jenkins-run.sh builds #23/#27, jenkins-rollback.sh build #30, argocd-status.sh) - the separate image-updater-ignore.sh re-run after the patch demo is skipped on purpose

### Group 4
- [x] Gitea: new token with repository Read+Write -> `JENKINS_GIT_WRITE_TOKEN` in secrets.env (Jenkins pushed 15a61e7)
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (offline; optional: `bash scripts/install-tools.sh --groovy` first)
- [x] WSL: `bash scripts/install-argocd.sh` → user ci + role ci applied (helm upgrade)
- [x] WSL: `bash scripts/create-secrets.sh` → jenkins-secrets with JENKINS_GIT_WRITE_TOKEN
- [x] WSL: `bash scripts/create-ci-token.sh` (admin login) → Secret cicd/jenkins-argocd-token (ArgoCD saw `sub: ci` in build #4)
- [x] WSL: commit + push (with [skip ci]) → Jenkins restarted with the new job (build #1 NOT_BUILT: first poll)
- [x] Live bugs found: ci needs `projects, get` (build #4); a crashing version is never rolled back by the Image Updater (build #7) - both fixed, see Problem / Fix
- [x] Recovery by hand: commit 1e8b8cf (tags 1.0.4 -> 1.0.2) → app-dev Synced/Healthy on 1.0.2, Image Updater `images_updated=0`, no bot commit (option (b) "no fight" confirmed)
- [x] WSL: `bash scripts/install-argocd.sh` AGAIN → role ci gets `projects, get` + get on image-updater/image-updater (helm upgrade; the ci token stays valid)
- [x] WSL: `bash scripts/demo/argocd-rbac.sh` → RESULT: PASS (55 cases incl. ci)
- [x] WSL: `bash scripts/demo/jenkins-status.sh` → RESULT: PASS (linter: "successfully validated")
- [x] Live bug found: build #10 ran for 68faf55 ([skip ci] at the end of a ~130-character title) - fixed, see Problem / Fix
- [x] WSL: `bash scripts/install-tools.sh --groovy` → groovy-run installed (offline loop guard test in validate.sh)
- [x] Script approval via JCasC: the two GitChangeSet signatures are approved after the restart with the new JCasC - proven by build #13 (the loop guard read getComment/getAuthorName with no RejectedAccessException)
- [x] WSL: `bash scripts/demo/jenkins-loop-guard.sh --push` → RESULT: PASS (40 s): 4 commits (2 bots, 104-character title, body-only marker), build NOT_BUILT
- [x] WSL: `bash scripts/demo/jenkins-run.sh` → RESULT: PASS (pipeline time: ...); Publish log "gap between them: N ms" (well under 1000), "both tags in ONE commit" (build #18: build SUCCESS, 2 findings fixed; build #23: 1.0.9, gap 49 ms, ONE commit, end check passed after waiting for Healthy)
- [x] WSL: `bash scripts/demo/jenkins-run.sh --commit` → polling build, RESULT: PASS (build #27, 1.0.11, gap 200 ms, ONE commit, 2026-12-16)
- [x] WSL: `bash scripts/demo/jenkins-rollback.sh` (build #14, 1.0.6 DEMO_BROKEN) → every check PASS except spec.info (timing, fixed): see "Live evidence" in Group 4
- [x] WSL: `bash scripts/demo/jenkins-rollback.sh` again (build #20, 1.0.8) → RESULT: PASS incl. spec.info "rolled back"; 1.0.8 tags in ONE updater commit
- [x] WSL: `bash scripts/demo/jenkins-run.sh` (build #23, 1.0.9) → SUCCESS, publish gap 49 ms, ONE updater commit, end check waited 40 s Progressing → Healthy, HPA ValidMetricFound afterwards
- [x] WSL: `bash scripts/demo/jenkins-rollback.sh` (build #25, 1.0.10) → rollback worked (Healthy on 1.0.9, ROLLBACK SUCCEEDED), demo FAIL: edge case not accepted + misleading 2/2 log - fixed, see Problem / Fix
- [x] WSL: `bash scripts/demo/jenkins-rollback.sh` (build #30, 1.0.12 → 1.0.11) → RESULT: PASS, normal case (2/2 commit by jenkins-gitops-galaxy, all checks run)
- [x] Browser: ArgoCD UI app-dev → Info shows "Pipeline build: #30 version 1.0.12" / "Pipeline result: FAILED: 1.0.12 - rolled back to 1.0.11" (2026-12-16)
- [x] Slack: "Deployed" (1.0.11, build #27) and "Deploy failed - automatically rolled back" (1.0.12 -> 1.0.11, build #30) arrived (2026-12-16)

### Group 5
Step 5a - Vault + External Secrets Operator installed (Vault not initialized yet):
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (offline; proven by the step 5b run, which includes every 5a check)
- [x] WSL: after the push: Applications `vault` and `external-secrets` Synced/Healthy, root Synced/Healthy (9 Applications; external-secrets OutOfSync/Progressing ~2 min during the first image pulls, then Synced/Healthy and stayed, 2026-12-16)
- [x] WSL: namespaces vault + external-secrets with Pod Security restricted, quota + LimitRange
- [x] WSL: vault-0 Running 1/1, PVC data-vault-0 Bound 1Gi; `vault status` → Initialized false, Sealed true, Storage Type raft, Version 2.2.2 (HA Enabled true: Raft storage always reports HA support, also with one node)
- [x] WSL: http://vault.192.168.0.122.nip.io/v1/sys/health answers (HTTP 501 = not initialized)
- [x] WSL: ESO: 3 pods Running; CRDs secretstores + externalsecrets present, NO clustersecretstores / pushsecrets (generators.* CRDs present - namespaced generator types, not switchable in the chart); webhook caBundle filled and the app stays Synced
- [x] WSL: `bash scripts/demo/argocd-status.sh` → RESULT: PASS (incl. vault, external-secrets)
- [x] WSL: `bash scripts/demo/argocd-rbac.sh` → RESULT: PASS (61 cases)
- [x] WSL: Group 1-4 still fine: `bash scripts/demo/jenkins-status.sh`, `bash scripts/demo/image-updater-status.sh`, `bash scripts/demo/db-status.sh` → RESULT: PASS
- [x] Proxmox: VM snapshot `group5a-done`

Step 5b - Vault initialized, configured, first secrets:
- [x] WSL: `bash scripts/install-tools.sh` → vault 2.2.2 installed, PATH check `OK`
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (incl. section 8)
- [x] WSL: after the push: ServiceAccount database/eso-vault exists, Application database Synced/Healthy (test Job PASS)
- [x] WSL: `git check-ignore -v security/secrets/vault-init.json` → matched by .gitignore (BEFORE vault-init.sh)
- [x] WSL: `bash scripts/vault-init.sh` → 7 steps OK; dev, staging and prod all IMPORTED from the existing Secrets (2026-12-16)
- [x] WSL: vault-init.json mode 600, second copy made; `git status` does not list it
- [x] WSL: `bash scripts/vault-init.sh` again → everything "kept" (6 "kept" lines)
- [x] WSL: `bash scripts/demo/vault-status.sh` → RESULT: PASS, 39 checks (incl. the real Kubernetes login of database/eso-vault and all refusals)
- [x] WSL: restart test: delete pod vault-0 → vault + root Applications stayed Synced (Progressing ~1 s, then Healthy) while sealed; vault-status.sh FAIL "sealed"; `bash scripts/vault-unseal.sh` → vault-status.sh PASS
- [x] WSL: Group 1-4 still fine: `bash scripts/demo/argocd-status.sh`, `bash scripts/demo/db-status.sh` → RESULT: PASS (9 apps Synced/Healthy)
- [x] Committed as e65cd2a

Step 5c - database passwords from Vault via ESO, managed roles, pg_hba:
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (51 PASS, incl. section 9). Vault was sealed after a VM/minikube restart; vault-unseal.sh fixed it ("no SecretStores in the cluster yet" at that time)
- [x] WSL: before the push: pod galaxy-db-1 RESTARTS/AGE noted; Vault unsealed (`bash scripts/demo/vault-status.sh` → PASS)
- [x] WSL: `kubectl apply -f argocd/projects/platform.yaml` (whitelist first), then push; database OutOfSync ~1 min, then Synced/Healthy
- [x] WSL: Application database Synced/Healthy; SecretStore vault Ready; 3 ExternalSecrets SecretSynced; 3 Secrets galaxy-db-role-app-* (basic-auth, 5 keys); test Job PASS
- [x] WSL: new and old Secrets hold the same password (cmp, nothing printed): dev same; staging/prod same after removing a trailing newline from the OLD Secrets (see Step 5c Problem / Fix)
- [x] WSL: galaxy-db-1 not restarted; Cluster managedRolesStatus: 3 reconciled, cannotReconcile null (RESTARTS 4, same start time as before)
- [x] WSL: `bash scripts/demo/db-secrets.sh` → RESULT: PASS (22 checks; pg_hba lines 1-5 operator, 6 sameuser, 7 reject, 8 default; cross logins "pg_hba.conf rejects connection"; CONNECT f|f|f)
- [x] WSL: Cluster spec no longer names the old Secrets; deleted galaxy-db-app-staging, galaxy-db-app-prod, galaxy-db-app; galaxy-db-app NOT re-created; db-secrets.sh + db-test-job.sh PASS again
- [x] WSL: sealed-Vault test: delete pod vault-0 → Secrets unchanged (same resourceVersion), database Degraded, logins still work; `bash scripts/vault-unseal.sh` (ExternalSecrets SecretSyncedError, database Synced/Degraded, db-test-job PASS while sealed) → "database: SecretStore(s) Ready / ExternalSecrets asked to sync now", LAST SYNC 0s, database Healthy; db-secrets.sh PASS
- [x] WSL: Group 1-4 still fine: argocd-status.sh, argocd-rbac.sh, db-status.sh, db-test-job.sh, db-persistence.sh, vault-status.sh → PASS (argocd-rbac 61 cases; argocd-status after a fresh argocd login - the session had expired)
- [x] Proxmox: VM snapshot `group5c-done`
- [x] Committed as d9579ec

Step 5d - app chart for three environments, app-staging + app-prod:
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (62 PASS, incl. section 10)
- [x] WSL: before: Vault unsealed (`bash scripts/demo/vault-status.sh` PASS); `kubectl get secrets -n app-dev` shows no database Secret; app-dev Synced/Healthy on 1.0.11
- [x] WSL: `bash scripts/install-argocd.sh` (RBAC: image-updater only app-dev) (Helm revision 5) → `bash scripts/demo/argocd-rbac.sh` PASS (72 cases; image-updater denied on app-staging/app-prod)
- [x] WSL: `kubectl apply -f argocd/projects/gitops-galaxy.yaml` (whitelist first), then push; all 11 Applications Synced/Healthy on 6dd219e
- [x] WSL: app-dev: availability loop during the sync shows only HTTP 200; SecretStore Ready, ExternalSecret gitops-galaxy-db-dev SecretSynced, Secret basic-auth 5 keys; ONE new backend pod, frontend pods unchanged; /var/run/secrets/database has the 5 keys as ..data links, group appuser (availability loop: see Step 5d Problem / Fix (live))
- [x] WSL: app-staging, app-prod created by root, Synced/Healthy; pages app-staging / app-prod show "Frontend 1.0.11 · Backend 1.0.11"
- [x] WSL: `bash scripts/demo/envs-status.sh` → RESULT: PASS (36 checks, 17 s; own login per env works, cross-env Vault paths 403)
- [x] WSL: `bash scripts/demo/image-updater-status.sh` → PASS; still only app-dev in the ImageUpdater
- [x] WSL: sealed test: delete pod vault-0 → app-dev/staging/prod Synced/Degraded, Secret in app-prod resourceVersion unchanged (161861), availability loop on app-prod during the whole test 360 x HTTP 200; `bash scripts/vault-unseal.sh` refreshed app-dev, app-prod, app-staging, database → all Healthy within 20 s
- [x] WSL: Group 1-5c still fine: argocd-status.sh (11 apps), db-secrets.sh, db-status.sh, vault-status.sh, envs-status.sh, jenkins-status.sh → PASS
- [x] Proxmox: VM snapshot `group5d-done`
- [x] Committed as 6dd219e

Step 5e - promotion dev -> staging -> prod by the pipeline:
- [x] WSL: 5e pushed; `git pull` → main has 95e2ed4 (Image Updater 1.0.13) and 8506786 (Jenkins spec.info)
- [x] Run #1 `bash scripts/demo/jenkins-promote.sh` (build #38): dev part OK (1.0.13 live, 343 s); "Promote to staging" REFUSED by the single-read gate (app-dev Progressing) - nothing committed, staging/prod 1.0.11, build FAILURE; build #39 NOT_BUILT (loop guard). See Step 5e Problem / Fix (live)
- [x] WSL: gate fix ade3f23 pushed (Jenkinsfile + ci/ are read per build - no Jenkins restart); build #40 NOT_BUILT (pollSCM saw the push, [skip ci])
- [x] WSL: `bash scripts/demo/jenkins-promote.sh --version 1.0.13` (build #41) → PASS: staging gate passed after 1 s, prod gate WAITED 63 s (the fix working live), staging + prod 1.0.13; #42 NOT_BUILT
- [x] WSL: `bash scripts/demo/jenkins-promote.sh --no-prod` (build #43) → PASS: 1.0.14 on dev + staging, "[Promote to prod] skipped: PROMOTE_TO_PROD=false", prod stayed 1.0.13 (spec.info unchanged); #44 NOT_BUILT
- [x] WSL: `bash scripts/demo/jenkins-promote-fail.sh` (build #45) → PASS: 1.0.15 passed dev; DEMO line; staging health check failed on purpose; ROLLBACK of app-staging to 1.0.14 (restore commit b276a75) passed the real health check; "Promote to prod" skipped; build FAILURE; dev keeps 1.0.15, not in ignoreTags; prod untouched on 1.0.13
- [x] WSL: `bash scripts/demo/jenkins-promote.sh --version 1.0.15` (build #47) → PASS: all three environments on 1.0.15; #48 NOT_BUILT
- [x] Jenkins UI: Build with Parameters, PROMOTE_VERSION=1.0.1 (build #52) → FAILURE in Prepare: "ERROR: PROMOTE_VERSION refused: app-dev runs 1.0.15 (values-dev-images.yaml on main), not 1.0.1 - only the version dev runs can be promoted"; Slack PROMOTE_BLOCKED; no commit (main stayed at f33c365)
- [x] WSL: regression `bash scripts/demo/jenkins-rollback.sh` (build #49) → PASS: broken 1.0.16, rollback 1/2 a28ed86 + 2/2 211d583, app-dev back on 1.0.15, staging/prod unchanged; `envs-status.sh` → PASS (36)
- [x] WSL: argocd-status.sh, image-updater-status.sh, jenkins-status.sh (incl. the 4 parameters) → PASS
- [x] Proxmox: VM snapshot `group5e-done`
- [x] Committed as b83e1c1 (5e) + ade3f23 (gate fix)

Step 5f - password rotation through Vault (one demo):
- [x] WSL: `bash scripts/validate.sh` → RESULT: PASS (75 PASS, incl. the 2 rotation checks of section 12)
- [x] WSL: pushed as f33c365 (only scripts and docs - no Jenkins restart, no ArgoCD change)
- [x] WSL: `bash scripts/demo/secret-rotation.sh prod` → REFUSED, exit 1, nothing changed
- [x] WSL: `bash scripts/demo/envs-status.sh` → PASS (start state)
- [x] WSL: `bash scripts/demo/secret-rotation.sh` (staging, force-sync) → 12 PASS; measured: Secrets 1 s / 1 s, PostgreSQL role 5 s, file in pod 39 s, total 48 s
- [x] WSL: `bash scripts/demo/secret-rotation.sh dev` (force-sync) → 12 PASS; measured: Secrets 1 s / 1 s, PostgreSQL role 6 s, file in pod 64 s, total 74 s
- [x] WSL: `bash scripts/demo/secret-rotation.sh staging --no-force` → 12 PASS; measured: Secrets 45 s / 45 s (ESO found the change by itself, refreshInterval 1m), PostgreSQL role 45 s, file in pod 72 s, total 81 s
- [x] Every run: old password refused, no pod restarted (same UIDs and restart counts), the other environments' hashes unchanged
- [x] WSL: afterwards `envs-status.sh`, `db-secrets.sh`, `argocd-status.sh` → PASS
- [x] Proxmox: VM snapshot `group5f-done`
- [x] Committed as f33c365

### Group 6
Step 6a - README, path check (the review checklist is private, outside the repository):
- [ ] WSL: `bash scripts/validate.sh` → RESULT: PASS (77 PASS, incl. section 13)
- [ ] WSL: read README.md on Gitea (Mermaid diagram renders, links work)
- [ ] WSL: dry run of the private review checklist against the clock; note the real minutes per row
- [ ] Committed as ...
