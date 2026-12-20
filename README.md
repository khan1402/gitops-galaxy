# GitOps Galaxy

GitOps Galaxy runs a small web app on Kubernetes with Helm, ArgoCD and a
Jenkins pipeline. The app is a Python FastAPI backend (system metrics API) and
a FastAPI/Jinja2 frontend (dashboard). A single Git repository on Gitea holds
the app code, the Helm chart and all GitOps configuration, and it is the only
source of truth.
ArgoCD (installed with Helm) deploys everything from that repository with the
app-of-apps pattern. The pipeline flow is:
1. Jenkins tests, builds (Kaniko) and scans (Trivy) every change, then publishes
   the images `zeek14/galaxy-backend` and `zeek14/galaxy-frontend` with one
   shared semver tag `X.Y.Z`.
2. The ArgoCD Image Updater writes the new patch version to Git for dev.
3. Jenkins promotes the version to staging and then to prod, with gates and
   rollback.

The database is PostgreSQL, run by the CloudNativePG operator. Its passwords
live only in HashiCorp Vault; the External Secrets Operator delivers them to
the cluster.

The cluster is a single-node Minikube in the Proxmox VM `gitops-galaxy`
(192.168.0.122). Every web UI is reached through Ingress at
`<name>.192.168.0.122.nip.io`.

**Tech stack (pinned versions):**

| Part | Version | Pinned in |
|---|---|---|
| Kubernetes (Minikube, Docker driver) | 1.37 (kubectl v1.37.4) | scripts/setup-cluster.sh, scripts/install-tools.sh |
| Helm CLI | v4.3.3 | scripts/install-tools.sh |
| ArgoCD | v3.6.6 (chart argo-cd 10.20.9) | scripts/install-argocd.sh, argocd/install/values.yaml |
| ArgoCD Image Updater | v1.5.1 (chart argocd-image-updater 1.5.3) | argocd/apps/image-updater.yaml |
| CloudNativePG operator | 1.31.0 (chart cloudnative-pg 0.30.0) | argocd/apps/cnpg-operator.yaml |
| PostgreSQL cluster | chart cluster 0.9.0, image postgresql 18.7 | argocd/apps/database.yaml, database/cluster-values.yaml |
| HashiCorp Vault | 2.2.2 (chart vault 0.35.0) | argocd/apps/vault.yaml, vault/values.yaml |
| External Secrets Operator | v2.15.0 (chart external-secrets 2.15.0) | argocd/apps/external-secrets.yaml |
| Jenkins | 2.580.3-lts-jdk21 | manifests/cicd/statefulset.yaml |
| Kaniko / Trivy / Python | executor v1.24.0-debug / 0.77.0 / 3.12-slim | ci/build-agent-pod.yaml |
| CLI tools | argocd v3.6.6, vault 2.2.2, kubeconform v0.8.0, crane v0.22.1 | scripts/install-tools.sh |

## Architecture

```mermaid
flowchart LR
  dev[Developer] -->|git push| gitea[(Gitea repo<br/>app + chart + GitOps config)]
  gitea -->|SCM polling, 1 min| jenkins[Jenkins pipeline<br/>namespace cicd]
  jenkins -->|Kaniko build, Trivy scan, push X.Y.Z| hub[(Docker Hub<br/>zeek14/galaxy-*)]
  hub -->|new patch tag, checked every 30 s| iu[ArgoCD Image Updater]
  iu -->|Git write-back<br/>values-dev-images.yaml| gitea
  jenkins -->|promotion commits<br/>values-staging/prod-images.yaml, spec.info| gitea
  gitea -->|poll ~30 s| argocd[ArgoCD<br/>root app = app of apps]
  jenkins -->|argocd CLI, scoped token ci:<br/>sync + wait + health| argocd
  argocd --> appdev[app-dev]
  argocd --> appstg[app-staging]
  argocd --> appprod[app-prod]
  vault[(Vault<br/>secret/gitops-galaxy/env/database)] -->|Kubernetes auth| eso[External Secrets Operator]
  eso --> secrets[Kubernetes Secrets<br/>per namespace]
  secrets -->|managed role passwords| cnpg[CloudNativePG<br/>PostgreSQL, namespace database]
  secrets -->|password file| backend[backend pods<br/>app-dev / app-staging / app-prod]
```

- **Git is the only source of truth.** Nothing in the cluster is changed by
  hand or by `kubectl` from the pipeline. Jenkins and the Image Updater
  change Git, and ArgoCD applies Git.
- **App of apps:** `argocd/root-app.yaml` deploys every file in
  `argocd/apps/` (11 Applications in all, with the root), wave by wave. The
  AppProjects in `argocd/projects/` limit what each Application may deploy and
  where.
- **dev** gets every new patch version from the Image Updater. **staging** and
  **prod** get a version only from Jenkins, and only after it passed the
  environment before.
- **One chart, three environments:** `charts/gitops-galaxy` with
  `values-<env>.yaml` (settings) and `values-<env>-images.yaml` (image tags,
  written by automation only).
- **Secrets:** Vault holds the database passwords. ESO logs in to Vault with
  each namespace's own ServiceAccount and writes the Secrets. CloudNativePG
  sets the role passwords from them, and the backend reads the password as a
  file that is updated in place.
- **Fast feedback:** ArgoCD reconciles every 30 s, the Image Updater checks
  every 30 s, and readiness probes with a 60 s progress deadline make a broken
  version fail within about a minute.

## Repository layout

```text
.
├── app/            backend + frontend source, Dockerfiles, unit tests
├── argocd/         ArgoCD: install values, root app, Applications, AppProjects, Image Updater config
├── charts/         the app's Helm chart (charts/gitops-galaxy) with values per environment
├── ci/             pipeline helper scripts and the Jenkins build pod (Kaniko, Trivy, tools)
├── database/       CloudNativePG cluster values, test Job, Vault SecretStore + ExternalSecrets
├── docs/           build log (decisions, problems, live tests)
├── external-secrets/  values for the External Secrets Operator chart
├── infra/          Proxmox VM creation (infra/proxmox/create-vm.sh)
├── manifests/      plain manifests: namespaces + quotas, storage, Ingress, Jenkins (cicd)
├── scripts/        setup, deploy, Vault and validation scripts; scripts/demo/ = review demos
├── security/       secrets.env.example (the real secrets.env and vault-init.json are gitignored)
├── vault/          Vault chart values and the Vault policies (vault/policies/)
└── Jenkinsfile     the GitOps pipeline
```

## Requirements → how they are met

In the wording and order of the task description. Demo commands run on the
WSL laptop; each demo prints PASS/FAIL per check.

| Requirement | How | Files | Demo command |
|---|---|---|---|
| Deploy a database with a pre-existing Helm chart | Official CloudNativePG charts (operator + cluster), deployed by ArgoCD | argocd/apps/cnpg-operator.yaml, argocd/apps/database.yaml, database/cluster-values.yaml | `bash scripts/demo/db-status.sh` |
| Persistent storage for the database | 2Gi PVC on StorageClass `standard`; the data survives a pod deletion | database/cluster-values.yaml | `bash scripts/demo/db-persistence.sh` |
| Custom Kubernetes Job that tests the database | Job connects, creates a table, inserts, selects; also an ArgoCD PostSync hook | database/test-job.yaml | `bash scripts/demo/db-test-job.sh` |
| Helm chart for the app (backend + frontend, Deployments, Services, ConfigMaps) | One chart with both components, Ingress, HPA, a post-install/upgrade hook and a `helm test` pod | charts/gitops-galaxy/ | `bash scripts/demo/helm-test.sh` |
| Configurable image versions, resource limits, environment variables | values.yaml holds every parameter; example override files | charts/gitops-galaxy/values.yaml, charts/gitops-galaxy/ci/ | `bash scripts/demo/helm-values-demo.sh` |
| Templating for different environments | `_helpers.tpl` names and labels; values files per environment | charts/gitops-galaxy/templates/_helpers.tpl, charts/gitops-galaxy/values-*.yaml | `helm template` dev vs prod (command below the table) |
| Helm rollback (review criterion) | Broken revision (bad readiness probe), then `helm rollback` in namespace helm-demo | scripts/demo/helm-rollback.sh | `bash scripts/demo/helm-rollback.sh` |
| Deploy ArgoCD with Helm; UI and CLI | Bootstrap install with the official chart; UI through Ingress, CLI with `--grpc-web` | scripts/install-argocd.sh, argocd/install/values.yaml | `bash scripts/demo/argocd-status.sh` |
| Connect the Git repository | Read-only Gitea token in the Secret `repo-gitops-galaxy` (namespace argocd, from secrets.env) | scripts/create-secrets.sh | `bash scripts/demo/argocd-status.sh` |
| RBAC for ArgoCD (least privilege) | `policy.default` empty; roles for developer (read-only), image-updater, ci; AppProjects fence kinds and namespaces | argocd/install/values.yaml, argocd/projects/ | `bash scripts/demo/argocd-rbac.sh` |
| Application resource pointing to Git; app of apps | Root Application deploys every Application in argocd/apps/ | argocd/root-app.yaml, argocd/apps/ | `bash scripts/demo/argocd-status.sh` |
| Delete removed resources only after new ones are deployed | `prune: true` + `PruneLast=true` | argocd/apps/app-dev.yaml | `bash scripts/demo/argocd-prune-last.sh --push` |
| Update only out-of-sync resources | `ApplyOutOfSyncOnly=true` | argocd/apps/app-dev.yaml | `bash scripts/demo/argocd-drift.sh` |
| Respect ignored fields | `ignoreDifferences` on the frontend replicas (HPA) + `RespectIgnoreDifferences=true` | argocd/apps/app-*.yaml | no script: show the file and the HPA in the UI |
| Continuous reconciliation, drift correction | `selfHeal: true`, reconciliation every 30 s | argocd/apps/app-dev.yaml, argocd/install/values.yaml | `bash scripts/demo/argocd-drift.sh` |
| Install the Image Updater | Official chart, ArgoCD Application | argocd/apps/image-updater.yaml, argocd/image-updater/values.yaml | `bash scripts/demo/image-updater-status.sh` |
| Local ArgoCD user for the Image Updater with RBAC | Account `image-updater`, role:image-updater (get + update on gitops-galaxy/app-dev) | argocd/install/values.yaml | `bash scripts/demo/argocd-rbac.sh` |
| Git write-back, semver, patches only | ImageUpdater CR: `~1.0`, write-back to values-dev-images.yaml | argocd/image-updater/app-dev.yaml | `bash scripts/demo/image-updater-patch.sh`, `bash scripts/demo/image-updater-ignore.sh` |
| Pipeline commits to Git, ArgoCD syncs | Jenkins builds and publishes X.Y.Z; Image Updater + pipeline commit to Git; ArgoCD syncs | Jenkinsfile, ci/gitops.sh, ci/argocd.sh | `bash scripts/demo/jenkins-run.sh --commit` |
| Pipeline manages ArgoCD Application resources | The pipeline updates `spec.info` (result) and the image values of the Applications through Git commits | ci/gitops.sh, argocd/apps/app-*.yaml | `bash scripts/demo/jenkins-run.sh` |
| Pipeline triggers syncs, monitors, rolls back | argocd CLI with the scoped token `ci`; failed health → rollback commits | ci/argocd.sh, ci/gitops.sh, ci/rollback-target.sh | `bash scripts/demo/jenkins-rollback.sh` |
| Namespaces separate the components | argocd, database, cicd, app-dev, app-staging, app-prod, helm-demo, vault, external-secrets | manifests/namespaces/namespaces.yaml | `kubectl get ns -l app.kubernetes.io/part-of=gitops-galaxy` |
| Secret management | No secret in Git; Secrets from security/secrets/secrets.env; database passwords in Vault | scripts/create-secrets.sh, security/secrets/secrets.env.example | `bash scripts/demo/vault-status.sh` |
| Resource quotas | ResourceQuota + LimitRange in every namespace that runs workloads | manifests/namespaces/quotas.yaml | `kubectl describe quota,limitrange -n app-dev` |
| Rollback strategies | Helm rollback; pipeline rollback on dev; restore commit on staging/prod | scripts/demo/helm-rollback.sh, Jenkinsfile | `bash scripts/demo/jenkins-rollback.sh`, `bash scripts/demo/jenkins-promote-fail.sh` |
| Extra: external secret management (Vault) with Helm and ArgoCD | Vault (Raft, Kubernetes auth, one policy per environment) + ESO; the chart renders SecretStore + ExternalSecret | vault/, external-secrets/values.yaml, database/vault-secrets.yaml, charts/gitops-galaxy/templates/database-login.yaml | `bash scripts/demo/vault-status.sh`, `bash scripts/demo/db-secrets.sh` |
| Extra: database password flow | Vault → ESO → Secret → CloudNativePG managed role + password file in the backend; pg_hba allows each role only its own database | database/cluster-values.yaml, charts/gitops-galaxy/templates/backend-deployment.yaml | `bash scripts/demo/envs-status.sh` |
| Extra: multi-environment (namespaces + values files) | app-dev, app-staging, app-prod from one chart | argocd/apps/app-*.yaml, charts/gitops-galaxy/values-*.yaml | `bash scripts/demo/envs-status.sh` |
| Extra: pipeline deploys to all environments, staging before prod | Stages "Promote to staging" and "Promote to prod" with a live + Git gate; a failure restores the previous version | Jenkinsfile, ci/gitops.sh | `bash scripts/demo/jenkins-promote.sh --version X.Y.Z`, `bash scripts/demo/jenkins-promote-fail.sh` |
| Bonus: password rotation | New password in Vault only; it reaches PostgreSQL and the running pod without a restart | scripts/demo/secret-rotation.sh | `bash scripts/demo/secret-rotation.sh` |
| Bonus: loop guard, Slack, offline validation | Bot and `[skip ci]` commits start no build; results in Slack; scripts/validate.sh | Jenkinsfile, ci/notify.sh, scripts/validate.sh | `bash scripts/demo/jenkins-loop-guard.sh --push` |

Dev vs prod from the same chart (offline, no cluster needed). It shows the
differences: replicas, environment name, database Secret, resource limits,
and the prune-demo ConfigMap (dev only):

```bash
diff <(helm template gitops-galaxy charts/gitops-galaxy -n app-dev -f charts/gitops-galaxy/values-dev.yaml -f charts/gitops-galaxy/values-dev-images.yaml) \
     <(helm template gitops-galaxy charts/gitops-galaxy -n app-prod -f charts/gitops-galaxy/values-prod.yaml -f charts/gitops-galaxy/values-prod-images.yaml)
```

The bonus features do not change the default behaviour. The demo failures
are switched on only by pipeline parameters (`DEMO_BROKEN`,
`DEMO_FAIL_STAGING`, default false).

## Setup from zero

Where each step runs is given in brackets.

1. **VM** (Proxmox host): `bash /root/create-vm.sh` (copy of
   infra/proxmox/create-vm.sh). Then on the VM (from the laptop):
   ```bash
   scp scripts/setup-cluster.sh galaxy-vm:/tmp/
   ssh galaxy-vm 'cloud-init status --wait'
   ssh galaxy-vm bash /tmp/setup-cluster.sh
   ```
   Reboot the VM once afterwards; Minikube starts by itself on every boot.
   `kubectl` on the laptop must reach the API at `https://192.168.0.122:8443`
   (manual: copy the Minikube kubeconfig to the laptop).
2. **Tools** (WSL laptop): `bash scripts/install-tools.sh` installs the pinned
   CLIs into `~/.local/bin` (add it to PATH). `--groovy` also installs the
   offline Jenkinsfile check.
3. **Secrets** (WSL laptop), never committed:
   ```bash
   cp security/secrets/secrets.env.example security/secrets/secrets.env
   chmod 600 security/secrets/secrets.env
   ```
   Fill in the values (Gitea tokens, Docker Hub token, Slack webhook, Jenkins
   and developer passwords). Each line in the example says where to get it.
4. **Deploy everything** (WSL laptop): `bash scripts/deploy-all.sh`. Its 8 steps:
   1. namespaces, ResourceQuotas, LimitRanges
   2. ArgoCD with Helm (scripts/install-argocd.sh)
   3. Secrets from secrets.env (scripts/create-secrets.sh)
   4. AppProjects
   5. root Application (app of apps)
   6. wait for cluster-base, cnpg-operator, vault, external-secrets
   7. Vault: `scripts/vault-init.sh` initializes, unseals and configures it and
      writes the database passwords. It also runs alone: `bash scripts/vault-init.sh`.
   8. wait for database, app-dev, app-staging, app-prod, jenkins,
      image-updater, root
5. **Token for Jenkins** (WSL laptop, once):
   ```bash
   argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin
   bash scripts/create-ci-token.sh
   ```
6. **Manual, outside the scripts:**
   - create the Gitea tokens, the Docker Hub token and the Slack webhook;
   - keep a second copy of `security/secrets/vault-init.json` (the only unseal
     key);
   - restart Jenkins after a change of the job parameters in
     manifests/cicd/jenkins-casc.yaml.

URLs: ArgoCD `http://argocd.192.168.0.122.nip.io/`, Jenkins
`http://jenkins.192.168.0.122.nip.io/`, app
`http://app-dev.192.168.0.122.nip.io/` (also `app-staging`, `app-prod`).

## After every VM boot

Minikube comes back by itself. On the WSL laptop:

```bash
bash scripts/vault-unseal.sh            # Vault starts SEALED after every restart
argocd admin initial-password -n argocd # admin password from the Secret argocd-initial-admin-secret (not stored anywhere else)
argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username admin
bash scripts/validate.sh --live         # offline checks + the read-only status demos
```

For the review, log in as `developer` instead (its password is
`ARGOCD_DEVELOPER_PASSWORD` in secrets.env). `argocd-status.sh` then also
checks the RBAC limit. The status demos one by one:
`scripts/demo/argocd-status.sh`, `vault-status.sh`, `db-status.sh`,
`db-secrets.sh`, `envs-status.sh`, `image-updater-status.sh`,
`jenkins-status.sh`.

## Daily operations

| Task | Command | What to expect |
|---|---|---|
| Normal release | push a change to `main` on Gitea (or `bash scripts/demo/jenkins-run.sh --commit`) | Polling starts a build within a minute. It publishes X.Y.Z, the Image Updater commits it, dev runs it, then Jenkins promotes it to staging and prod. Slack reports the result. About 9-12 min. |
| Promote a version without a build | Jenkins "Build with Parameters": `PROMOTE_VERSION=X.Y.Z`, or `bash scripts/demo/jenkins-promote.sh --version X.Y.Z` | Accepted only for the version app-dev runs (else FAILURE in Prepare, "PROMOTE_VERSION refused"), and only if a pipeline build recorded it as passed on dev (spec.info "Pipeline result" `SUCCESS: X.Y.Z live...` or `... rolled back to X.Y.Z`), else the gate of "Promote to staging" refuses it. About 3-5 min. |
| Stop after staging | `PROMOTE_TO_PROD=false`, or `bash scripts/demo/jenkins-promote.sh --no-prod` | prod keeps its version; the log says "[Promote to prod] skipped". |
| Rollback | automatic in the pipeline (demo: `bash scripts/demo/jenkins-rollback.sh`) | A failed version on dev is added to the Image Updater's ignoreTags and the tags go back (two `[skip ci]` commits). On staging/prod one restore commit brings back the previous version. The build ends FAILURE with "ROLLBACK SUCCEEDED". |
| Rotate a database password | `bash scripts/demo/secret-rotation.sh` (staging; `dev`; `prod --yes`) | New password in Vault only; both Secrets in ~1 s, PostgreSQL in 5-6 s, the file in the running pod in 39-72 s; the old password is refused; no pod restarts. |

After a demo that commits through a bot (Image Updater, Jenkins), run
`git pull` before your next own commit.

## Security notes

- **Never in Git:** `security/secrets/secrets.env` and
  `security/secrets/vault-init.json` (gitignored). Kubernetes Secrets are made
  by `scripts/create-secrets.sh`; the ArgoCD token of `ci` goes straight into
  a Secret (`scripts/create-ci-token.sh`). Scripts never print a value or put
  one on a command line.
- **Vault:** one policy per environment (`vault/policies/app-dev.hcl`,
  `app-staging.hcl`, `app-prod.hcl`, `database.hcl`) with `read` on its own
  path only. Each Kubernetes auth role is bound to one ServiceAccount
  (`eso-vault`) in one namespace, with audience `vault`.
- **ArgoCD RBAC:** `policy.default` is empty (no rule = no access).
  `developer` is read-only on project gitops-galaxy. `image-updater` may get +
  update gitops-galaxy/app-dev. `ci` may get + sync the gitops-galaxy
  Applications and read a few others. `admin` is used only for setup.
- **AppProjects:** each Application may deploy only its own kinds into its own
  namespaces (argocd/projects/).
- **PostgreSQL pg_hba:** each role `app_<env>` may log in (scram-sha-256) only
  to its own database. Every other database is rejected, and CONNECT is not
  granted either.
- **Pod Security:** every project namespace enforces `restricted`, except
  `cicd` (`baseline`, for the Kaniko builds). The Jenkins build pods have no Kubernetes rights: Jenkins
  never deploys with kubectl.
- **Guards:** `secret-rotation.sh prod` is refused without `--yes`.
  `PROMOTE_VERSION` accepts only the version dev runs. The loop guard ends
  builds for commits by the bots or with `[skip ci]` as NOT_BUILT, so
  pipeline commits never start a new build.

## Validation

- `bash scripts/validate.sh` is offline and needs no cluster. 13 sections:
  YAML/shell lint, `helm lint` + kubeconform for every values file, pinned
  third-party charts, AppProject fences, the ArgoCD RBAC policy, the pipeline
  scripts against a throw-away Git repository, the Vault scripts against a
  throw-away Vault, database and pg_hba consistency, environments, promotion,
  password rotation, and the paths named in this README.
  Self-tests prove that the checks fail on known-bad copies.
- `bash scripts/validate.sh --live` also runs the read-only status demos
  against the cluster.
- `scripts/demo/*-status.sh` (plus `db-secrets.sh`, `envs-status.sh`) are
  read-only and print PASS/FAIL per check. The other demos change something
  on purpose and say what in their header.

## Troubleshooting

Every row is a problem met while building this project (details in
docs/build-log.md).

| Symptom | Cause | Fix |
|---|---|---|
| Applications `database`, `app-*` Degraded after a VM boot; `vault-status.sh` FAIL "sealed" | Vault starts sealed after every restart | `bash scripts/vault-unseal.sh` (it also asks ESO to refresh at once) |
| `argocd-status.sh` FAIL "argocd CLI logged in" | the CLI session expired | `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer` |
| `argocd login` asks "certificate is valid for ingress.local ... Proceed insecurely" | without a port the CLI tests TLS on 443 | give the server with `:80` as above |
| A demo stops at "no pipeline is running now" | a build is still running, or polling started one after a push | wait until it ends in the Jenkins UI; bot and `[skip ci]` commits end as NOT_BUILT |
| `argocd-prune-last.sh` FAIL "local main is the same commit as origin/main" | the Image Updater or Jenkins committed to Gitea since your last pull | `git pull` |
| "Promote to staging" refused at once while app-dev was Progressing (build #38) | the gate read the app once; the HPA reports Progressing after a rollout | fixed: the gate waits up to 180 s; the failure reason shows the last state |
| `argocd-status.sh` "app-dev runs the newest commit" fails right after a push | ArgoCD polls Gitea only every ~30 s | the script requests a refresh and waits up to 40 s; run it again |
| A `[skip ci]` commit started a full build (build #10) | Jenkins' change log cuts titles at 72 characters | fixed: the loop guard reads the full commit message |
| `PROMOTE_VERSION=X.Y.Z` passes Prepare but "Promote to staging" is refused | dev runs X.Y.Z because the Image Updater deployed it (e.g. image-updater-patch.sh); no pipeline build recorded it as passed | promote only a version a build passed: run a build (`bash scripts/demo/jenkins-run.sh`), then promote its version |
| `helm-values-demo.sh` takes longer than 60 s | the first run downloads the images to the node | run it once before the review |
| The Image Updater checked but never updated (`images_considered=0`) | the configured image did not match a live image of the Application | see docs/build-log.md, Group 3 |
