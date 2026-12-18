# Review runbook - GitOps Galaxy (45 min)

The script for the live review: what to prepare, which demo to run when, what
to say, what to do when something is slow, and how to get back to the start
state. Every command runs on the WSL laptop, in the repository root, unless
the row says otherwise. Requirements and setup: README.md. Why things are
built this way, and every problem met: docs/build-log.md. Each row of the
demo order names the review criteria it covers.

Version names used below (each is the next free patch at that moment; the
demos print the real numbers):
- **V**: what all three environments run at the start (at the time of
  writing 1.0.15);
- **P**: the patch pushed by the Image Updater demo (deployed to dev by the
  Image Updater, never recorded by the pipeline);
- **N**: built by the first pipeline run (P + 1);
- **M**: built by the promotion-failure run (N + 1);
- **B**: the broken version of the rollback demo (M + 1).

**Rule behind the order:** a version can be promoted only if a pipeline build
recorded it as passed on dev.
- `ci/gitops.sh` `gate_promote` needs app-dev's spec.info "Pipeline result" to
  be `SUCCESS: <v> live...` or `... rolled back to <v>`.
- So P (deployed by the Image Updater alone) is refused at "Promote to staging".
- Every promotion below therefore promotes a version the same build just
  passed on dev.

## T-30 min checklist

| # | Where | Action | Expected |
|---|---|---|---|
| 1 | Proxmox | VM 600 "gitops-galaxy" is running (Minikube starts by itself on boot) | VM up |
| 2 | WSL | `kubectl get nodes` | node Ready |
| 3 | WSL | `bash scripts/vault-unseal.sh` | "unsealed" or "already unsealed", ESO refreshed |
| 4 | WSL | `argocd login argocd.192.168.0.122.nip.io:80 --grpc-web --plaintext --username developer` | logged in (password: `ARGOCD_DEVELOPER_PASSWORD` in secrets.env) |
| 5 | WSL | `git pull` and `git status` | local main = Gitea main, working tree clean (argocd-prune-last.sh refuses otherwise) |
| 6 | WSL | `bash scripts/demo/argocd-status.sh`, `bash scripts/demo/vault-status.sh`, `bash scripts/demo/db-status.sh`, `bash scripts/demo/image-updater-status.sh`, `bash scripts/demo/jenkins-status.sh` | each RESULT: PASS |
| 7 | WSL | `bash scripts/demo/envs-status.sh` | PASS; **dev, staging and prod on the same version V**, all Synced/Healthy, no rollout running (secret-rotation.sh at minute 2 needs quiet pods). If they differ: see Reset |
| 8 | Jenkins UI | job gitops-galaxy: no build running, build queue empty | Jenkins idle (the Jenkins demos refuse to start while a build runs) |
| 9 | WSL | `bash scripts/demo/helm-values-demo.sh` once (warm-up) | PASS; the images are now on the node, so the timed run stays under 60 s |
| 10 | Browser | open tabs: ArgoCD `http://argocd.192.168.0.122.nip.io/` (logged in), Jenkins `http://jenkins.192.168.0.122.nip.io/job/gitops-galaxy/`, Slack #deployments, `http://app-dev.192.168.0.122.nip.io/`, `http://app-staging.192.168.0.122.nip.io/`, `http://app-prod.192.168.0.122.nip.io/`, the Gitea repository (commits of main), README.md | all load |
| 11 | WSL | two terminals in the repository root: **T1** (demos), **T2** (the three pipeline builds) | ready |

## Demo order (40 min, 5 min spare)

The demo order has three parts:
1. **Minutes 0-9, no build running:** the demos that change app-dev/staging/prod.
2. **Minutes 9-40:** three pipeline builds run one after the other in T2. The
   minutes use the middle of each script's own estimate:
   - jenkins-run.sh: 9-12 min;
   - jenkins-promote-fail.sh: 9-12 min;
   - jenkins-rollback.sh: 6-9 min.
3. **While a build runs, T1 shows only demos that do not touch
   app-dev/staging/prod:** helm-demo, database and vault namespaces,
   read-only checks, and the Q&A.

| Min | Term. | Review criterion | Command / UI action | What to show | What to say | Expected | Leaves behind |
|---|---|---|---|---|---|---|---|
| 0-2 | T1 | ArgoCD installed (UI, components, CLI); Git integration; Application tracking | `bash scripts/demo/argocd-status.sh`; UI: the `root` Application tree | components ready; every Application Synced/Healthy; developer sees only project gitops-galaxy | "Git on Gitea is the only source of truth. ArgoCD was installed with Helm once; the root Application deploys every Application in argocd/apps/ from Git." | PASS | nothing changed |
| 2-4 | T1 | Additional features (rotation); external secrets retrieved | `bash scripts/demo/secret-rotation.sh` | the chain with timings; old password refused; same pod UIDs | "Only Vault is written. ESO, the operator and the kubelet carry it; no restart." (measured: 48 s on staging) | 12 PASS | new staging DB password. Runs first: it checks that no pod of any environment is replaced |
| 4-6 | T1 | Continuous reconciliation; safe deletion (PruneLast) | `bash scripts/demo/argocd-drift.sh`; `bash scripts/demo/argocd-prune-last.sh --push` | OutOfSync → self-heal of only the drifted object; new ConfigMap first, rollout, old ConfigMap pruned last | "selfHeal corrects drift within seconds; PruneLast deletes only after the new resources are healthy." | two PASS | app-dev Synced; one `[skip ci]` commit on main (its polling build ends NOT_BUILT) |
| 6-9 | T1 | Image Updater running, logs show checks, configuration; write-back for patches; minor/major ignored | `bash scripts/demo/image-updater-status.sh`; `bash scripts/demo/image-updater-patch.sh`; `bash scripts/demo/image-updater-ignore.sh`; `git pull` | check every ~30 s; commit by argocd-image-updater to values-dev-images.yaml; dev on P; minor + major pushed, nothing changed | "The constraint ~1.0 allows only 1.0.x. The Image Updater writes to Git; ArgoCD deploys it." | three PASS | **dev on P** (not promotable: no pipeline record); staging + prod on V |
| 9-10 | T2 | CI/CD end to end: code change triggers the pipeline | `bash scripts/demo/jenkins-run.sh --commit` | the empty commit is pushed; SCM polling starts the build | "A push to main is the trigger. Jenkins polls Gitea every minute because a webhook cannot reach this home network." | "SCM polling started build #n"; the build runs to about minute 20 | build 1 running: N on dev, then staging, then prod |
| 10-19 | T1 (build 1 runs) | Custom chart; values customisation; Go templates; helm test; Helm rollback; database chart, pods, test Job, persistence; RBAC least privilege | the `helm template` diff (Q&A 1); `bash scripts/demo/helm-values-demo.sh`; `bash scripts/demo/helm-test.sh`; `bash scripts/demo/helm-rollback.sh`; `bash scripts/demo/db-status.sh`; `bash scripts/demo/db-test-job.sh`; `bash scripts/demo/db-persistence.sh`; `bash scripts/demo/argocd-rbac.sh` | chart tree; 0.9.0, new limits and env vars live; test pod Succeeded; failed revision, then rollback; Cluster healthy, Job log, same PVC after pod deletion; allow/deny per user | "The Helm demos use their own namespace helm-demo, because ArgoCD creates no Helm release. The database uses the official CloudNativePG charts with a 2Gi volume. policy.default is empty: no rule means no access." | all PASS | helm-demo release on its stable revision; new PostgreSQL pod, same data (namespaces helm-demo and database only) |
| 19-21 | T1 | CI/CD workflow result; changes pass tests before promotion; pipeline updates Application resources; multi-environment; promotion through all environments | T2 result; Jenkins stage view; Slack; spec.info in the UI; `bash scripts/demo/envs-status.sh`; `git pull` | stages Test + build → Scan → Publish → Image Updater → Deploy → Health check → Record in Git → Promote to staging → Promote to prod; the gate lines; all three on N | "N is promoted only after dev passed it (live gate + the result recorded in Git), and prod only after staging passed it." | T2 PASS; envs-status PASS | **all three on N**, each with a SUCCESS result |
| 21-22 | T2 | Promotion: failed deployments do not promote | `bash scripts/demo/jenkins-promote-fail.sh` (full build, no `--version`) | build 2 starts with DEMO_FAIL_STAGING=true | "The failure is a labelled demo; everything after it is the real rollback path." | the build runs to about minute 32 | build 2 running |
| 22-31 | T1 (build 2 runs) | External secrets: stored in Vault, retrieved, authentication; explanations; documentation, directory structure, chart best practices, code quality | `bash scripts/demo/vault-status.sh`; `bash scripts/demo/db-secrets.sh`; Q&A 5-8 in the ArgoCD UI; README.md (requirement table), repository tree, Chart.yaml + values.yaml comments | Vault unsealed, one policy per environment, wrong namespace/audience/ServiceAccount refused; logins to the own database only; app of apps and sync waves in the UI | "Vault checks the ServiceAccount token with the Kubernetes API. validate.sh checks everything offline in 13 sections." | two PASS | nothing changed (read-only) |
| 31-32 | T1 | Failed deployments do not promote | T2 result; Jenkins log; Slack DEMO message | M passed dev; staging health check failed (DEMO); ROLLBACK of staging to N; "Promote to prod" skipped; prod untouched | "M stays on dev and is not added to ignoreTags: it passed dev. Staging is back on N with one restore commit." | PASS (build FAILURE on purpose) | dev M (SUCCESS recorded), staging N (restored), prod N |
| 32-33 | T2 | Pipeline rollback: deploy broken, detect, roll back | `bash scripts/demo/jenkins-rollback.sh` | build 3 starts with DEMO_BROKEN=true | "B starts and exits at once; the pipeline must notice and undo it." | the build runs to about minute 40 | build 3 running |
| 33-40 | T1 (build 3 runs) | Explanations: hooks, dependencies, helm test, ArgoCD architecture, benefits of external secrets, RBAC; then the rollback result | Q&A 2-4, 6, 11-16; at the end the T2 result | B crashes; Deployments Degraded after 60 s; rollback 1/2 (ignoreTags) + 2/2 (tags back); app-dev on M; "Promote to staging skipped" | "Two `[skip ci]` commits: first stop the Image Updater from choosing B, then put the tags back. A failed version never reaches staging." | PASS (build FAILURE, "ROLLBACK SUCCEEDED") | dev M (B ignored, result "rolled back to M"), staging + prod N |

**When a build runs long:**
- The upper estimates (12 + 12 + 9 min) end at about minute 45.
- If build 1 ends after minute 21, or build 2 has not started by minute 23:
  skip the live jenkins-promote-fail.sh, show build #45 in Jenkins instead,
  and go to jenkins-rollback.sh.
- The rollback build also shows that a failed version is not promoted
  ("Promote to staging" skipped).

## Fallbacks

| Demo | If it fails or is slow |
|---|---|
| argocd-status.sh | FAIL "argocd CLI logged in": log in again (checklist #4). Newest commit not seen yet: it refreshes and waits 40 s, so run it again. |
| secret-rotation.sh | "start state consistent" FAIL: an earlier change is still on its way; wait a minute and run it again. Evidence: build-log Step 5f checklist (48 s / 74 s / 81 s). |
| argocd-prune-last.sh --push | "local main is the same commit as origin/main" FAIL: `git pull`, run again. |
| image-updater-patch.sh | Takes 45-75 s by design (30 s check interval). If no commit appears: `bash scripts/demo/image-updater-status.sh` (last check, ignore list). Evidence: build-log Group 3 (66 s, 1.0.1 → 1.0.2). |
| Any Jenkins demo | "no pipeline is running now" FAIL: a polling build of a bot or `[skip ci]` commit is still finishing (it ends NOT_BUILT within seconds). Wait 30 s and run it again. |
| jenkins-run.sh --commit | Slow: keep T1 on the helm-demo/database demos and the Q&A; start nothing that changes app-dev/staging/prod. If it fails: show build #27 (code-change build) and the promotion builds #41/#47 in Jenkins, and the build-log "Live-test checklist". |
| Helm demos | helm-values-demo.sh slow: it was not warmed up (checklist #9); continue, it still passes. If one fails: the helm history of the release in helm-demo, and the build-log Group 1 checklist (helm-rollback 37 s PASS). |
| db-persistence.sh | The new pod takes longer: wait; the operator recreates it on the same PVC. Evidence: build-log Group 1/2 checklist. |
| vault-status.sh / db-secrets.sh | "sealed": `bash scripts/vault-unseal.sh`, run again. |
| jenkins-promote-fail.sh | Skipped or failed: build #45 (1.0.15 passed dev, staging rolled back to 1.0.14 by restore commit b276a75, prod untouched). |
| jenkins-rollback.sh | Slow (6-9 min): continue with the Q&A. If it fails: build #49 (rollback 1/2 a28ed86, 2/2 211d583). |
| A promotion refused (on request) | Jenkins UI "Build with Parameters", `PROMOTE_VERSION=1.0.1` → FAILURE in Prepare. Evidence: build #52. A version that only the Image Updater deployed (P) passes Prepare but is refused at the gate of "Promote to staging": no pipeline recorded it as passed. |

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
| After the full order above (dev M with "rolled back to M", staging + prod N) | `bash scripts/demo/jenkins-promote.sh --version M` | all three on M (3-5 min + 70 s); the gate accepts M because the rollback recorded "rolled back to M" |
| Environments differ and dev's version has a pipeline record (`SUCCESS: <v> live...` or `... rolled back to <v>` in app-dev's spec.info) | `bash scripts/demo/jenkins-promote.sh --version <the version dev runs>` | all three on that version |
| dev runs a version only the Image Updater deployed (after image-updater-patch.sh) | `bash scripts/demo/jenkins-run.sh` (a full build, 9-12 min) | a new version, passed and promoted to all three |
| argocd-prune-last.sh again | `git pull`, then `bash scripts/demo/argocd-prune-last.sh --push` | it switches the generation back (a ↔ b) |
| Helm demos again | run them again | helm-values-demo.sh brings the release back to its base values first |
| db-persistence.sh, argocd-drift.sh, secret-rotation.sh, jenkins-promote-fail.sh, jenkins-rollback.sh again | run them again (no build running) | each run starts from the current state |
| Vault sealed in between | `bash scripts/vault-unseal.sh` | unsealed, ESO refreshed |
| Before any own commit | `git pull` | local main = Gitea main |
