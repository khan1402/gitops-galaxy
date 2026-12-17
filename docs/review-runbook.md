# Review runbook - GitOps Galaxy (45 min)

The script for the live review: what to prepare, which demo to run when, what
to say, what to do when something is slow, and how to get back to the start
state. Every command runs on the WSL laptop, in the repository root, unless
the row says otherwise. Requirements and setup: README.md. Why things are
built this way, and every problem met: docs/build-log.md. Review criteria:
docs/task/review-criteria.md.

Version names used below:
- **V** = the version all three environments run at the start (at the time
  of writing 1.0.15);
- **N** = the version the pipeline builds in the review;
- **P** = the next patch, pushed by the Image Updater demo;
- **B** = the broken version of the rollback demo.

Each is the next free patch at that moment. The demos print the real
numbers.

## T-30 min checklist

| # | Where | Action | Expected |
|---|---|---|---|
| 1 | Proxmox | VM 600 "gitops-galaxy" is running (Minikube starts by itself on boot) | VM up |
| 2 | WSL | `kubectl get nodes` | node Ready |
| 3 | WSL | `bash scripts/vault-unseal.sh` | "unsealed" or "already unsealed", ESO refreshed |
| 4 | WSL | `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer` | logged in (password: `ARGOCD_DEVELOPER_PASSWORD` in secrets.env) |
| 5 | WSL | `git pull` and `git status` | local main = Gitea main, working tree clean (argocd-prune-last.sh refuses otherwise) |
| 6 | WSL | `bash scripts/demo/argocd-status.sh`, `bash scripts/demo/vault-status.sh`, `bash scripts/demo/db-status.sh`, `bash scripts/demo/image-updater-status.sh`, `bash scripts/demo/jenkins-status.sh` | each RESULT: PASS |
| 7 | WSL | `bash scripts/demo/envs-status.sh` | PASS; **dev, staging and prod all on the same version V**, Synced/Healthy. If not: `bash scripts/demo/jenkins-promote.sh --version <the version dev runs>` (3-5 min) |
| 8 | Jenkins UI | job gitops-galaxy: no build running, build queue empty | Jenkins idle (a demo refuses to start while a build runs) |
| 9 | WSL | `bash scripts/demo/helm-values-demo.sh` once (warm-up) | PASS; the images are now on the node, so the timed run stays under 60 s |
| 10 | Browser | open tabs: ArgoCD `http://argocd.192.168.0.122.nip.io/` (logged in), Jenkins `http://jenkins.192.168.0.122.nip.io/job/gitops-galaxy/`, Slack #deployments, `http://app-dev.192.168.0.122.nip.io/`, `http://app-staging.192.168.0.122.nip.io/`, `http://app-prod.192.168.0.122.nip.io/`, the Gitea repository (commits of main), README.md | all load |
| 11 | WSL | two terminals in the repository root: **T1** (demos), **T2** (long pipeline runs) | ready |

Why the start state matters:
- The order below needs all three environments on the same version.
- `jenkins-promote-fail.sh --version` needs staging BEHIND dev. The Image
  Updater demo creates that state just before it.

## Demo order (38 min, 7 min spare)

Long builds run in T2 while T1 shows demos that touch only the namespaces
helm-demo, database and vault, never app-dev/staging/prod.

| Min | Criterion (review-criteria.md) | Command / UI action | What to show | What to say | Expected | Leaves behind |
|---|---|---|---|---|---|---|
| 0-2 | ArgoCD installed (UI, components, CLI); Git integration; Application tracking | T1: `bash scripts/demo/argocd-status.sh`; UI: the `root` Application tree | components ready; every Application Synced/Healthy; developer sees only project gitops-galaxy; app-dev on the newest commit | "Git on Gitea is the only source of truth. ArgoCD was installed with Helm once; the root Application deploys every Application in argocd/apps/ from Git." | PASS | nothing changed |
| 2-3 | CI/CD end to end: code change triggers the pipeline | T2: `bash scripts/demo/jenkins-run.sh --commit` | the empty commit is pushed; SCM polling starts build #n | "A push to main is the trigger. Jenkins polls Gitea every minute because a webhook cannot reach this home network." | "SCM polling started build #n"; it keeps running (9-12 min) | build running: N on dev, then staging, then prod |
| 3-7 | Custom chart with all components; values customisation; Go templates; helm test; Helm rollback | T1: the `helm template` diff (Q&A 1); `bash scripts/demo/helm-values-demo.sh`; `bash scripts/demo/helm-test.sh`; `bash scripts/demo/helm-rollback.sh` | chart tree (Chart.yaml, values.yaml, templates/, hooks/, tests/); image 0.9.0, new limits and env vars live; test pod Succeeded; failed revision, then rollback | "One chart, values decide the differences. The Helm demos use their own namespace helm-demo, because ArgoCD creates no Helm release." | three PASS | helm-demo release on its stable revision |
| 7-10 | Database from a pre-existing chart; pods run; test Job; persistence | T1: `bash scripts/demo/db-status.sh`; `bash scripts/demo/db-test-job.sh`; `bash scripts/demo/db-persistence.sh` | Cluster healthy, PVC Bound; Job log (connect, create, insert, select); new pod UID, same PVC UID, row still there | "Official CloudNativePG charts, 2Gi volume. The Job also runs after every sync as a PostSync hook." | three PASS | new PostgreSQL pod, same data |
| 10-13 | RBAC least privilege; external secrets: stored in Vault, retrieved, authentication | T1: `bash scripts/demo/argocd-rbac.sh`; `bash scripts/demo/vault-status.sh`; `bash scripts/demo/db-secrets.sh` | allow/deny per user; Vault unsealed, one policy per environment, wrong namespace/audience/ServiceAccount refused; ESO Secrets synced, logins to the own database only | "policy.default is empty: no rule means no access. Vault checks the ServiceAccount token with the Kubernetes API." | three PASS | nothing changed |
| 13-15 | CI/CD workflow result; pipeline updates Application resources; multi-environment; promotion through all environments | T2 result; Jenkins stage view; Slack; T1: `git pull`; `bash scripts/demo/envs-status.sh` | stages Test + build → Scan → Publish → Image Updater → Deploy → Health check → Record in Git → Promote to staging → Promote to prod; spec.info in the UI; all three on N | "Every forward update on dev is the Image Updater's commit. Staging and prod get N only after the environment before passed." | T2 PASS; envs-status PASS | **all three on N** |
| 15-17 | Continuous reconciliation; safe deletion (PruneLast) | T1: `bash scripts/demo/argocd-drift.sh`; `bash scripts/demo/argocd-prune-last.sh --push` | OutOfSync → self-heal of only the drifted object; new ConfigMap first, rollout, old ConfigMap pruned last | "selfHeal corrects drift within seconds; PruneLast deletes only after the new resources are healthy." | two PASS | app-dev Synced; one `[skip ci]` commit on main (no build) |
| 17-20 | Image Updater running, logs show checks; write-back for patches; minor/major ignored | T1: `bash scripts/demo/image-updater-status.sh`; `bash scripts/demo/image-updater-patch.sh`; `bash scripts/demo/image-updater-ignore.sh`; `git pull` | check every ~30 s; commit by argocd-image-updater to values-dev-images.yaml; dev on P; minor + major pushed, nothing changed | "The constraint ~1.0 allows only 1.0.x. The Image Updater writes to Git; ArgoCD deploys it." | three PASS | **dev on P, staging + prod on N (staging behind dev)** |
| 20-22 | Additional features: secret rotation | T1: `bash scripts/demo/secret-rotation.sh` | the chain with timings; old password refused; same pod UIDs | "Only Vault is written. ESO, the operator and the kubelet carry it; no restart." (measured: 48 s on staging) | 12 PASS | new staging DB password |
| 22-27 | Promotion: changes pass tests first; failed deployments do not promote | T1: `bash scripts/demo/jenkins-promote-fail.sh --version P`; Slack DEMO message | gate passes on dev; staging health check fails (DEMO); ROLLBACK of staging; "Promote to prod" skipped; prod untouched | "The failure is a labelled demo; everything after it is the real rollback path. P is not added to dev's ignoreTags: it passed dev." | PASS (build FAILURE on purpose) | dev P, staging N (restored), prod N |
| 27-36 | Pipeline rollback: deploy broken, detect, roll back | T1: `bash scripts/demo/jenkins-rollback.sh`; meanwhile answer Q&A (ArgoCD architecture, hooks, dependencies) | broken B crashes; Deployments Degraded after 60 s; rollback 1/2 (ignoreTags) + 2/2 (tags back); app-dev on P | "Two `[skip ci]` commits: first stop the Image Updater from choosing B, then put the tags back." | PASS (build FAILURE, "ROLLBACK SUCCEEDED") | dev P (B ignored), staging + prod N |
| 36-38 | Documentation; directory structure; chart best practices; code quality | README.md (requirement table), repository tree, Chart.yaml + values.yaml comments, docs/build-log.md | headers in every file; validate.sh sections | "validate.sh checks everything offline in 13 sections, with self-tests that prove the checks can fail." | - | - |

## Fallbacks

| Demo | If it fails or is slow |
|---|---|
| argocd-status.sh | FAIL "argocd CLI logged in": log in again (checklist #4). Newest commit not seen yet: it refreshes and waits 40 s, so run it again. |
| jenkins-run.sh --commit | Not finished at minute 13: do the Q&A on Helm/GitOps until it ends; do not start argocd-drift.sh or image-updater-patch.sh while it deploys. If it fails: show build #27 (code-change build, 1.0.11) and the promotion builds #41/#47 in Jenkins, and docs/build-log.md "Live-test checklist". |
| Helm demos | helm-values-demo.sh slow: it was not warmed up (checklist #9); continue, it still passes. If one fails: the helm history of the release in helm-demo, and the build-log Group 1 checklist (helm-rollback 37 s PASS). |
| db-persistence.sh | The new pod takes longer: wait; the operator recreates it on the same PVC. Evidence: build-log Group 1/2 checklist. |
| vault-status.sh / db-secrets.sh | "sealed": `bash scripts/vault-unseal.sh`, run again. |
| argocd-prune-last.sh --push | "local main is the same commit as origin/main" FAIL: `git pull`, run again. |
| image-updater-patch.sh | Takes 45-75 s by design (30 s check interval). If no commit appears: `bash scripts/demo/image-updater-status.sh` (last check, ignore list); evidence: build-log Group 3 (66 s, 1.0.1 → 1.0.2). |
| secret-rotation.sh | "start state consistent" FAIL: an earlier change is still on its way; wait a minute, run again. Evidence: build-log Step 5f checklist (48 s / 74 s / 81 s). |
| jenkins-promote-fail.sh --version P | Refused because staging already runs P: run `bash scripts/demo/image-updater-patch.sh` first (dev gets a newer patch), then use that version. Evidence: build #45. |
| jenkins-rollback.sh | Slow (6-9 min): continue with the Q&A. If it fails: build #49 in Jenkins (rollback 1/2 a28ed86, 2/2 211d583). |
| Promotion refused for a wrong version (on request) | Jenkins UI "Build with Parameters", `PROMOTE_VERSION=1.0.1` → FAILURE in Prepare. Evidence: build #52. |

## Q&A cheat sheet

1. **Helm Go templates.** Templates are Go `text/template` files with Sprig
   functions. `{{ .Values.x }}` reads values, `include` calls named templates
   from `_helpers.tpl` (names, labels, image), and `if`/`range` add or repeat
   blocks. `values.yaml` holds the defaults, and the files given later override
   them. Dev vs prod from the same chart:
   ```bash
   diff <(helm template gitops-galaxy charts/gitops-galaxy -n app-dev -f charts/gitops-galaxy/values-dev.yaml -f charts/gitops-galaxy/values-dev-images.yaml) \
        <(helm template gitops-galaxy charts/gitops-galaxy -n app-prod -f charts/gitops-galaxy/values-prod.yaml -f charts/gitops-galaxy/values-prod-images.yaml)
   ```
   This shows the differences: replicas, environment name, the database
   Secret, resource limits, and the prune-demo ConfigMap (dev only).
2. **Why Helm.** One chart bundles all manifests of the app as one versioned
   package. Releases can be upgraded, rolled back (`helm history`,
   `helm rollback`) and tested (`helm test`). Values files make it reusable
   across environments without copied YAML.
3. **Lifecycle hooks.** `templates/hooks/release-check-job.yaml` is a
   post-install/post-upgrade Job that checks the real page shows the expected
   versions. Under ArgoCD it runs as a PostSync hook. Delete policies:
   `before-hook-creation`, `hook-succeeded` (a failed run stays for its log).
   `templates/tests/test-health.yaml` is the `helm test` pod.
4. **Dependencies.** In Helm 3+ they are listed under `dependencies:` in
   Chart.yaml (Helm 2 used requirements.yaml). `helm dependency update` fetches
   them into charts/ and pins them in Chart.lock. This chart has none. The
   database charts are pinned separately as ArgoCD Applications (multi-source:
   the official chart plus the values file from Git).
5. **GitOps, pull vs push.** In the push model a pipeline runs
   `kubectl`/`helm` against the cluster and needs cluster credentials. In the
   pull model, used here, ArgoCD runs inside the cluster, pulls Git every 30 s
   and applies it. The pipeline only changes Git, and its build pods have no
   Kubernetes rights.
6. **ArgoCD architecture.**
   - argocd-server: UI, API and CLI endpoint, login and RBAC.
   - repo-server: clones Git and renders Helm with `helm template`.
   - application-controller: compares live and desired state, syncs and
     self-heals.
   - redis: cache.
   - applicationset-controller.
   - Dex and notifications are disabled (argocd/install/values.yaml).
7. **Application CRD and app of apps.** An Application names the source
   (repo, path or chart, version), the destination (cluster, namespace), the
   project and the sync policy. `argocd/root-app.yaml` points at `argocd/`, so
   each Application file there becomes a child. A new file in Git = a new
   Application.
8. **Sync waves.** The `argocd.argoproj.io/sync-wave` annotation orders the
   children:
   - 0 cluster-base (namespaces, quotas);
   - 1 cnpg-operator, vault, external-secrets;
   - 2 database, app-dev, app-staging, app-prod;
   - 3 jenkins, image-updater.

   Inside `database`: the ServiceAccount and SecretStore (-2) come before the
   ExternalSecrets (-1), and those before the Cluster (0). A wave starts only
   when the one before is Healthy.
9. **Image Updater write-back.** The ImageUpdater CR
   (argocd/image-updater/app-dev.yaml) checks Docker Hub every 30 s with
   semver `~1.0` and allowTags `X.Y.Z`. It commits the new tags to
   `values-dev-images.yaml` on main with its own Gitea token, and ArgoCD
   deploys that commit. Git stays the record of what runs.
10. **Why promotion is done by Jenkins, not the Image Updater.** The Image
    Updater would deploy any new patch to every environment it watches, with
    no test between them. Jenkins promotes only the version dev runs, after
    a live gate (Synced + Healthy on that version) and a Git gate (the result
    recorded as SUCCESS). A failure restores staging/prod in one commit.
11. **RBAC roles.**
    - `policy.default` is empty, so no rule means no access.
    - developer: read-only on project gitops-galaxy.
    - image-updater: get + update on gitops-galaxy/app-dev.
    - ci: get + sync on gitops-galaxy, read on root/image-updater; scoped token.
    - admin: setup only.

    AppProjects add a second fence: allowed kinds and namespaces per
    Application.
12. **Vault Kubernetes auth.** ESO asks Kubernetes for a short-lived token
    of the ServiceAccount `eso-vault`, audience `vault`. Vault checks it with
    the TokenReview API, and the role accepts only that ServiceAccount in that
    namespace. The token gets one policy: read on that environment's path.
13. **ESO vs plain Secrets.**
    - A plain Secret is base64 in etcd and has to come from somewhere,
      usually a file or Git.
    - With Vault, the value has one home. Access is per identity and policy,
      and versions are kept.
    - ESO only copies the value into the namespace that needs it.
    - Rotation = one write to Vault.
14. **How CNPG applies a new password.** The Secret has the label
    `cnpg.io/reload=true`. The operator sees the change, runs ALTER ROLE for
    the managed role, and records the Secret resourceVersion in
    `managedRolesStatus.passwordStatus`.
15. **Why no pod restarts on rotation.** PostgreSQL applies ALTER ROLE live.
    The backend gets the password as a mounted Secret volume (not an env
    var), and the kubelet updates the file in place on its next sync (39-72 s
    measured).
16. **How rollback avoids loops.**
    - The dev rollback is two commits: 1/2 puts B into the Image Updater's
      ignoreTags (the pipeline waits until the live ImageUpdater has it),
      then 2/2 puts the tags back. The Image Updater therefore never picks B
      again.
    - All pipeline commits are by jenkins-gitops-galaxy with `[skip ci]`.
      The loop guard ends their polling build as NOT_BUILT
      (`bash scripts/demo/jenkins-loop-guard.sh --push`).

## Reset (when a demo has to run again)

| Situation | Command | Result |
|---|---|---|
| After the full order above (dev P, staging + prod N) | `bash scripts/demo/jenkins-promote.sh --version P` | all three on P (3-5 min + 70 s) |
| jenkins-promote-fail.sh again | `bash scripts/demo/image-updater-patch.sh`, then `bash scripts/demo/jenkins-promote-fail.sh --version <the new patch>` | staging behind dev again |
| argocd-prune-last.sh again | `git pull`, then `bash scripts/demo/argocd-prune-last.sh --push` | it switches the generation back (a ↔ b) |
| Helm demos again | run them again | helm-values-demo.sh brings the release back to its base values first |
| db-persistence.sh, argocd-drift.sh, secret-rotation.sh, jenkins-rollback.sh again | run them again | each run starts from the current state (rotation: one more new password) |
| Vault sealed in between | `bash scripts/vault-unseal.sh` | unsealed, ESO refreshed |
| Before any own commit | `git pull` | local main = Gitea main |
