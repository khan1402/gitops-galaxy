// Jenkinsfile - gitops-galaxy CI/CD pipeline (GitOps: Jenkins builds, Git decides, ArgoCD deploys).
//
// Runs in Jenkins (namespace cicd), job "gitops-galaxy" (manifests/cicd/jenkins-casc.yaml).
// Started by SCM polling (Jenkins checks main on Gitea every minute - Gitea
// cannot reach Jenkins for a webhook) or by hand: "Build with Parameters".
// Parameter DEMO_BROKEN=true publishes a version that crashes at start, to
// show the automatic rollback (scripts/demo/jenkins-rollback.sh).
//
//  0. Loop guard        (controller, no pod) skip a polling build when every new
//                       commit is a bot commit or has [skip ci]
//  1. Prepare           next free version X.Y.Z, tools, ArgoCD token check
//  2. Test + build      in parallel: Ruff/Bandit/pytest | Kaniko builds both images
//                       into tar files (not pushed yet) | Trivy database download
//  3. Scan              Trivy on the tars: stop on a CRITICAL vulnerability with a fix
//  4. Publish           crane uploads both images as ci-build-N, then tags both X.Y.Z
//                       right after each other (about 1 s apart)
//  5. Image Updater     wait for its Git commit: values-dev-images.yaml = X.Y.Z
//  6. Deploy (ArgoCD)   argocd app sync + watch: app-dev Synced, Healthy, pods on X.Y.Z
//  7. Health check      through the Ingress: HTTP 200, page shows X.Y.Z, 2 frontend pods
//  8. Record in Git     spec.info of the Application app-dev (bot commit, [skip ci]);
//                       the root app applies it - the pipeline manages the Application
// A failure in 1-3 publishes nothing: app-dev keeps its version.
// A failure in 4-7 starts the ROLLBACK, two Git commits: 1/2 adds X.Y.Z to
// ignoreTags; after the live ImageUpdater has it, 2/2 sets both image tags to
// the version the Image Updater itself would choose (highest allowed, not
// ignored - ci/rollback-target.sh). ArgoCD deploys it, the health check runs again. The build still ends FAILED - the new version
// was bad. (Image Updater v1.5.1 cannot roll back a CRASHING version by itself:
// docs/build-log.md, Group 4.)
//
// Jenkins never uses kubectl: the build pod has no Kubernetes token. It changes
// Git (ci/gitops.sh) and talks to ArgoCD with the argocd CLI and the token of
// the ArgoCD user "ci" (ci/argocd.sh): get + sync only.

pipeline {
    // No pod for the loop guard: it only reads the change log, so a skipped
    // build costs no pod start. The CI/CD stage below brings its own pod.
    agent none

    options {
        timestamps()
        ansiColor('xterm')
        disableConcurrentBuilds()                       // one pipeline at a time: one writer of main
        buildDiscarder(logRotator(numToKeepStr: '30'))
        timeout(time: 30, unit: 'MINUTES')
    }

    environment {
        REPO_URL          = 'https://gitea.kood.tech/zeeshankhan/gitops-galaxy.git'
        IMAGE_REPO_PREFIX = 'zeek14/galaxy'             // zeek14/galaxy-backend, zeek14/galaxy-frontend
        APP               = 'app-dev'                   // the ArgoCD Application the Image Updater updates
        // Author of the pipeline's own Git commits. Must stay in BOT_AUTHORS.
        BOT_NAME          = 'jenkins-gitops-galaxy'
        BOT_EMAIL         = 'jenkins@gitops-galaxy.local'
        // Commits by these names never start a build (loop guard). The Image
        // Updater's name is git.user in argocd/image-updater/values.yaml.
        BOT_AUTHORS       = 'argocd-image-updater,jenkins-gitops-galaxy'
        // argocd CLI: the ArgoCD server inside the cluster (plain HTTP, see
        // server.insecure in argocd/install/values.yaml). The CLI reads these.
        ARGOCD_SERVER     = 'argocd-server.argocd.svc.cluster.local:80'
        ARGOCD_OPTS       = '--plaintext --grpc-web'
        // Health check: the ingress controller's Service + the app-dev host
        // name = the same path a user's request takes (Ingress -> frontend -> backend).
        INGRESS_URL       = 'http://ingress-nginx-controller.ingress-nginx.svc.cluster.local/'
        SMOKE_HOST        = 'app-dev.192.168.0.122.nip.io'
        // jq for the argocd container (its image has none). Static binary,
        // pinned and checked against the SHA-256 published with the release.
        JQ_VERSION        = '1.8.2'
        JQ_SHA256         = 'b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f'
        JQ                = '.ci-bin/jq'                // relative to the workspace
    }

    stages {
        stage('Loop guard') {
            steps {
                script { loopGuard() }
            }
        }

        stage('CI/CD') {
            when {
                beforeAgent true                        // no pod at all for a skipped build
                expression { env.SKIP_BUILD != 'true' }
            }
            agent {
                kubernetes {
                    yamlFile 'ci/build-agent-pod.yaml'
                }
            }
            stages {
                stage('Prepare') {
                    steps {
                        container('tools') {
                            sh '''
                                echo ">>> [Prepare] tools"
                                apk add --no-cache --quiet bash curl git jq python3 py3-yaml
                                git config --global --add safe.directory '*'
                                mkdir -p .ci-bin
                                curl -fsSL --retry 3 -o "$JQ" \
                                  "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-linux-amd64"
                                echo "${JQ_SHA256}  ${JQ}" | sha256sum -c -
                                chmod 755 "$JQ"
                                git log -1 --format='>>> [Prepare] build commit %h by %an: %s'
                            '''
                            withCredentials([usernamePassword(credentialsId: 'gitea',
                                    usernameVariable: 'GIT_USERNAME', passwordVariable: 'GIT_PASSWORD')]) {
                                script {
                                    env.VERSION_LINE = sh(script: 'bash ci/gitops.sh line', returnStdout: true).trim()
                                    env.PREVIOUS_VERSION = sh(script: 'bash ci/gitops.sh images', returnStdout: true).trim().tokenize(' ')[0]
                                }
                                sh 'bash ci/gitops.sh ignored > ignored.txt'
                            }
                        }
                        container('crane') {
                            // Every tag of both images on Docker Hub: one file per image
                            // (a rollback target must exist for BOTH) + all together
                            // (every used version, for the next free version).
                            sh 'for c in backend frontend; do crane ls "$IMAGE_REPO_PREFIX-$c" > "registry-tags-$c.txt"; done; ' +
                               'cat registry-tags-backend.txt registry-tags-frontend.txt > registry-tags.txt'
                        }
                        container('tools') {
                            script {
                                env.VERSION = sh(script: 'bash ci/next-version.sh "$VERSION_LINE" registry-tags.txt ignored.txt',
                                                 returnStdout: true).trim()
                            }
                            sh 'echo ">>> [Prepare] ignoreTags on main: $(tr "\\n" " " < ignored.txt)"'
                        }
                        container('argocd') {
                            withCredentials([string(credentialsId: 'argocd-ci-token', variable: 'ARGOCD_AUTH_TOKEN')]) {
                                sh 'bash ci/argocd.sh whoami'
                            }
                        }
                        script {
                            def broken = params.DEMO_BROKEN == true
                            currentBuild.displayName = "#${env.BUILD_NUMBER} ${env.VERSION}${broken ? ' DEMO_BROKEN' : ''}"
                            echo ">>> [Prepare] new version ${env.VERSION} (line ${env.VERSION_LINE}.x); " +
                                 "app-dev runs ${env.PREVIOUS_VERSION}; DEMO_BROKEN=${broken}"
                        }
                    }
                }

                stage('Test + build') {
                    failFast true
                    parallel {
                        stage('Test') {
                            steps {
                                container('python') {
                                    sh 'rm -rf reports'
                                    sh 'bash ci/code-checks.sh backend'
                                    sh 'bash ci/code-checks.sh frontend'
                                }
                            }
                        }
                        stage('Build') {
                            steps {
                                container('kaniko') {
                                    // --no-push + --tar-path: the image is saved as a file in the
                                    // workspace. Docker Hub gets it only in "Publish", after the
                                    // tests and the scan passed - a tag on Docker Hub is enough
                                    // for the Image Updater to deploy it.
                                    // --cleanup: reset Kaniko's filesystem between the two builds.
                                    sh '''
                                        for c in backend frontend; do
                                          echo ">>> [Build] Kaniko: $IMAGE_REPO_PREFIX-$c:$VERSION"
                                          /kaniko/executor \
                                            --context "$WORKSPACE/app/$c" \
                                            --dockerfile "$WORKSPACE/app/$c/Dockerfile" \
                                            --build-arg APP_VERSION="$VERSION" \
                                            --label org.opencontainers.image.version="$VERSION" \
                                            --label org.opencontainers.image.revision="${GIT_COMMIT:-unknown}" \
                                            --destination "$IMAGE_REPO_PREFIX-$c:$VERSION" \
                                            --no-push --tar-path "$WORKSPACE/$c.tar" \
                                            --cleanup
                                        done
                                    '''
                                }
                            }
                        }
                        stage('Trivy DB') {
                            steps {
                                container('trivy') {
                                    // Download the vulnerability database while the build runs.
                                    sh 'trivy image --download-db-only --quiet && echo ">>> [Trivy DB] ready"'
                                }
                            }
                        }
                    }
                }

                stage('Scan') {
                    steps {
                        container('trivy') {
                            // Report HIGH + CRITICAL, but only FAIL on CRITICAL with a fix available.
                            sh '''
                                for c in backend frontend; do
                                  echo ">>> [Scan] Trivy $c.tar - HIGH + CRITICAL (report only)"
                                  trivy image --quiet --skip-db-update --scanners vuln --ignore-unfixed \
                                    --severity HIGH,CRITICAL --exit-code 0 --input "$c.tar"
                                  echo ">>> [Scan] Trivy $c.tar - gate: fail on CRITICAL with a fix available"
                                  trivy image --quiet --skip-db-update --scanners vuln --ignore-unfixed \
                                    --severity CRITICAL --exit-code 1 --input "$c.tar"
                                done
                            '''
                        }
                    }
                }

                stage('Publish') {
                    steps {
                        script {
                            // From here on a tag may exist on Docker Hub: any failure
                            // means "roll back" (the version goes into ignoreTags).
                            env.PUBLISHED = 'true'
                            guarded("publishing ${env.VERSION} to Docker Hub failed") {
                                container('crane') {
                                    // Two phases, so that both X.Y.Z tags appear about 1 s apart:
                                    //   1. upload: both images under tags the Image Updater ignores
                                    //      (not X.Y.Z): ci-build-N. This is the slow part (layers).
                                    //   2. tag: "crane tag" adds X.Y.Z to both, one after the other -
                                    //      only a small manifest upload each, the layers are there.
                                    // Uploading X.Y.Z directly took ~11 s between the two images: an
                                    // Image Updater run in between committed the backend alone.
                                    // DEMO_BROKEN: phase 1 also makes ci-build-N-broken = a copy with a
                                    // start command that exits at once (crane mutate --cmd); phase 2
                                    // tags that copy as X.Y.Z. App code and Dockerfiles stay untouched.
                                    sh '''
                                        src="ci-build-$BUILD_NUMBER"
                                        for c in backend frontend; do
                                          repo="$IMAGE_REPO_PREFIX-$c"
                                          echo ">>> [Publish] 1/2 upload $repo:ci-build-$BUILD_NUMBER"
                                          crane push "$c.tar" "$repo:ci-build-$BUILD_NUMBER"
                                          if [ "${DEMO_BROKEN:-false}" = "true" ]; then
                                            echo ">>> [Publish] DEMO_BROKEN: $repo:ci-build-$BUILD_NUMBER-broken = the built image, but it exits at start"
                                            crane mutate "$repo:ci-build-$BUILD_NUMBER" \
                                              --cmd "sh,-c,echo DEMO_BROKEN - Jenkins build $BUILD_NUMBER made this image exit on purpose >&2; exit 1" \
                                              --tag "$repo:ci-build-$BUILD_NUMBER-broken"
                                            src="ci-build-$BUILD_NUMBER-broken"
                                          fi
                                        done
                                        # Both tags IN PARALLEL (one after the other took ~2-3 s each,
                                        # 5 s in all - an Image Updater run fell in between again).
                                        # Each job notes when its tag exists (/proc/uptime: seconds with
                                        # 2 decimals, in every container); the gap is the difference.
                                        echo ">>> [Publish] 2/2 tag both images $src as $VERSION, in parallel ($(date -u +%T))"
                                        rm -f .tagged-backend .tagged-frontend
                                        crane tag "$IMAGE_REPO_PREFIX-backend:$src" "$VERSION" && cut -d' ' -f1 /proc/uptime > .tagged-backend &
                                        pid_b=$!
                                        crane tag "$IMAGE_REPO_PREFIX-frontend:$src" "$VERSION" && cut -d' ' -f1 /proc/uptime > .tagged-frontend &
                                        pid_f=$!
                                        ok=true
                                        wait "$pid_b" || ok=false
                                        wait "$pid_f" || ok=false
                                        if [ "$ok" != true ] || [ ! -s .tagged-backend ] || [ ! -s .tagged-frontend ]; then
                                          echo ">>> [Publish] ERROR: crane tag failed for $([ -s .tagged-backend ] || echo 'backend ')$([ -s .tagged-frontend ] || echo frontend)"
                                          exit 1
                                        fi
                                        gap_ms=$(awk -v b="$(cat .tagged-backend)" -v f="$(cat .tagged-frontend)" \
                                                   'BEGIN { d = (b - f) * 1000; if (d < 0) d = -d; printf "%d", d }')
                                        echo ">>> [Publish] both $VERSION tags exist; gap between them: ${gap_ms} ms (10 ms steps)"
                                        : > build-info.txt
                                        for c in backend frontend; do
                                          repo="$IMAGE_REPO_PREFIX-$c"
                                          echo "$c: $repo:$VERSION@$(crane digest "$repo:$VERSION") (from $src)" >> build-info.txt
                                        done
                                        echo "commit: ${GIT_COMMIT:-unknown}" >> build-info.txt
                                        cat build-info.txt
                                    '''
                                }
                                archiveArtifacts artifacts: 'build-info.txt', fingerprint: true
                            }
                        }
                    }
                }

                stage('Image Updater') {
                    when { expression { env.DEPLOY_FAILED != 'true' } }
                    steps {
                        script {
                            echo ">>> [Image Updater] waiting for its Git commit: ${env.VERSION} in values-dev-images.yaml " +
                                 "(it checks Docker Hub every 30 s)"
                            guarded("the Image Updater did not write ${env.VERSION} to Git within 120 s") {
                                container('tools') {
                                    withCredentials([usernamePassword(credentialsId: 'gitea',
                                            usernameVariable: 'GIT_USERNAME', passwordVariable: 'GIT_PASSWORD')]) {
                                        def out = sh(script: 'bash ci/gitops.sh wait-images "$VERSION" 120',
                                                     returnStdout: true).trim()
                                        echo ">>> [Image Updater] main commit ${out.tokenize(' ')[1]} sets ${env.VERSION}"
                                    }
                                }
                            }
                        }
                    }
                }

                stage('Deploy (ArgoCD)') {
                    when { expression { env.DEPLOY_FAILED != 'true' } }
                    steps {
                        script {
                            guarded("ArgoCD could not roll out ${env.VERSION} (sync failed or Deployment Degraded)") {
                                argocd('bash ci/argocd.sh deploy "$APP" "$VERSION" 180')
                            }
                        }
                    }
                }

                stage('Health check') {
                    when { expression { env.DEPLOY_FAILED != 'true' } }
                    steps {
                        script {
                            guarded("the health check of ${env.VERSION} through the Ingress failed") {
                                container('tools') {
                                    sh 'bash scripts/smoke-test.sh "$INGRESS_URL" "$VERSION"'
                                }
                            }
                        }
                    }
                }

                stage('Rollback') {
                    when { expression { env.DEPLOY_FAILED == 'true' } }
                    steps {
                        script { rollback() }
                    }
                }

                stage('Record in Git') {
                    when { expression { env.DEPLOY_FAILED != 'true' } }
                    steps {
                        script {
                            env.RESULT_TEXT = "SUCCESS: ${env.VERSION} live"
                            // The deploy worked; a problem here only makes the build UNSTABLE.
                            catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
                                recordInGit("ci(jenkins): app-dev runs ${env.VERSION} (build #${env.BUILD_NUMBER})", '')
                                argocd('bash ci/argocd.sh refresh root && ' +
                                       'bash ci/argocd.sh wait-info "$APP" "Pipeline result" "$RESULT_TEXT" 90')
                            }
                            currentBuild.description = "${env.VERSION} live on app-dev"
                            echo ">>> [Done] ${env.VERSION} is live on app-dev"
                        }
                    }
                }
            }
            post {
                always {
                    junit testResults: 'reports/*.xml', allowEmptyResults: true
                }
                success {
                    notifySlack('SUCCESS', "Version ${env.VERSION} is live on http://${env.SMOKE_HOST}/")
                }
                unstable {
                    notifySlack('SUCCESS', "Version ${env.VERSION} is live, but recording the result in Git failed.")
                }
                failure {
                    script {
                        if (env.PUBLISHED != 'true') {
                            currentBuild.description = "failed before publish - nothing deployed"
                            notifySlack('BLOCKED', "Build #${env.BUILD_NUMBER} failed before publishing " +
                                        "(test, build or scan). app-dev still runs ${env.PREVIOUS_VERSION ?: 'its version'}.")
                        } else if (env.ROLLBACK_OK == 'true') {
                            notifySlack('ROLLED_BACK', "Version ${env.VERSION} failed: ${env.FAIL_REASON}. " +
                                        "Rolled back to ${env.ROLLBACK_VERSION}; ${env.VERSION} is in ignoreTags.")
                        } else {
                            notifySlack('ROLLBACK_FAILED', "Version ${env.VERSION} failed: ${env.FAIL_REASON}. " +
                                        "The automatic rollback did not finish - check app-dev in ArgoCD.")
                        }
                    }
                }
            }
        }
    }
}

// --- Helpers ---------------------------------------------------------------

// Loop guard: a build started by SCM polling runs only if at least one new
// commit needs it. Bot commits (BOT_AUTHORS) and commits with "[skip ci]" in
// the title do not: the Image Updater's tag commits and the pipeline's own
// ignoreTags/spec.info commits would otherwise start the next build, forever.
// Builds started by hand or by API always run. A skipped build ends NOT_BUILT.
def loopGuard() {
    boolean byPolling = !currentBuild.getBuildCauses('hudson.triggers.SCMTrigger$SCMTriggerCause').isEmpty()
    List commits = changeLog()
    List bots = env.BOT_AUTHORS.tokenize(',')
    echo ">>> [Loop guard] started by ${byPolling ? 'SCM polling (new commits on main)' : 'a person or an API call'}; " +
         "${commits.size()} new commit(s):"
    int needed = 0
    for (c in commits) {
        String verdict = loopGuardVerdict(c.author, c.message, bots)
        if (verdict == 'needs a build') {
            needed++
        }
        echo "      ${c.id}  ${c.author}: ${firstLine(c.message)}  -> ${verdict}"
    }
    if (!byPolling) {
        echo '>>> [Loop guard] RUN: started by hand - only polling builds are filtered'
    } else if (commits.isEmpty()) {
        def prev = currentBuild.previousBuild
        if (prev != null) {
            // Evidence for the reason (see emptyChangeLogReason): this build
            // waited in the queue while #N ran (one build at a time), so it
            // starts about when #N ends.
            long gap = Math.round((currentBuild.startTimeInMillis - prev.startTimeInMillis) / 1000.0d)
            long took = Math.round(prev.duration / 1000.0d)
            echo ">>> [Loop guard] this build started ${gap} s after build #${prev.number} started " +
                 "(#${prev.number} took ${took} s)"
        }
        skipBuild(emptyChangeLogReason(prev == null ? null : prev.number))
    } else if (needed == 0) {
        skipBuild("all ${commits.size()} new commit(s) are bot commits or [skip ci]")
    } else {
        echo ">>> [Loop guard] RUN: ${needed} commit(s) need a build"
    }
}

def skipBuild(String reason) {
    env.SKIP_BUILD = 'true'
    currentBuild.result = 'NOT_BUILT'
    currentBuild.description = "Skipped: ${reason}"
    echo ">>> [Loop guard] SKIP: ${reason}"
}

// The commits of this build (since the previous build), as plain strings.
// The job loads the Jenkinsfile with a full checkout (lightweight(false) in
// jenkins-casc.yaml), so the change log exists before any pod starts.
// @NonCPS: the change log objects cannot be saved between pipeline steps.
// Read from the git plugin's change set (hudson.plugins.git.GitChangeSet):
//   authorName  the name IN the commit (committer by default) - NOT
//               entry.author.fullName: that is a Jenkins user looked up by
//               the name, and created from the e-mail's local part when no
//               such user exists ("jenkins" for jenkins@gitops-galaxy.local)
//   comment     the FULL message (title + body) - NOT entry.msg: the title
//               cut at the last space before 72 characters, which drops a
//               "[skip ci]" at the end of a long title
// Both getters are not on the sandbox whitelist; jenkins-casc.yaml approves
// exactly these two (security.scriptApproval). Checked in the git plugin source.
@NonCPS
def changeLog() {
    def out = []
    for (changeSet in currentBuild.changeSets) {
        for (entry in changeSet.items) {
            out.add([id: entry.commitId.substring(0, 7), author: entry.authorName ?: '', message: entry.comment ?: ''])
        }
    }
    return out
}

// --- loop guard rule: begin (scripts/validate.sh runs this part offline) ---
// loopGuardVerdict(author, message, bots): does this ONE commit need a build?
//   a bot author (exact name)         -> no build
//   "[skip ci]" anywhere in the FULL message (title or body) -> no build
def loopGuardVerdict(String author, String message, List bots) {
    if (bots.contains(author)) {
        return 'bot author - no build'
    }
    if (firstLine(message).contains('[skip ci]')) {
        return '[skip ci] in the title - no build'
    }
    if ((message ?: '').contains('[skip ci]')) {
        return '[skip ci] in the message body - no build'
    }
    return 'needs a build'
}

// emptyChangeLogReason(previous build number or null): why a POLLING build
// has no new commits. Checked in the source (git plugin GitSCM, polling):
// polling compares main with the checkout data of the NEWEST build. A poll
// right after build #N started - before #N recorded its checkout - falls back
// to an older build, finds main "not built" and queues one more build; #N then
// builds those commits, so that build's change log (since #N) is empty.
def emptyChangeLogReason(Integer previous) {
    if (previous == null) {
        return 'no new commits to inspect: first build of this job (nothing to compare with)'
    }
    return "no new commits since build #${previous} - it already built them (the poll overlapped with its start)"
}

def firstLine(String message) {
    String m = (message ?: '').trim()
    int nl = m.indexOf('\n')
    return nl < 0 ? m : m.substring(0, nl).trim()
}
// --- loop guard rule: end ---

// guarded(reason) { ... }: run a deploy step. If it fails, the stage is red,
// the build is FAILED, the remaining deploy stages are skipped and the
// "Rollback" stage runs.
def guarded(String reason, Closure body) {
    env.DEPLOY_FAILED = 'true'
    env.FAIL_REASON = reason
    catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
        body()
        env.DEPLOY_FAILED = 'false'
        env.FAIL_REASON = ''
    }
}

// argocd(script): run a shell command in the argocd container with the ci token.
def argocd(String script) {
    container('argocd') {
        withCredentials([string(credentialsId: 'argocd-ci-token', variable: 'ARGOCD_AUTH_TOKEN')]) {
            sh script
        }
    }
}

// recordInGit(message, ignore): commit spec.info (+ ignoreTags) with the write token.
def recordInGit(String message, String ignore) {
    container('tools') {
        withCredentials([usernamePassword(credentialsId: 'gitea-write',
                usernameVariable: 'GIT_USERNAME', passwordVariable: 'GIT_PASSWORD')]) {
            withEnv(["RECORD_MESSAGE=${message}", "RECORD_IGNORE=${ignore}"]) {
                sh '''
                    bash ci/gitops.sh record \
                      --build "#$BUILD_NUMBER version $VERSION" \
                      --result "$RESULT_TEXT" \
                      --message "$RECORD_MESSAGE" \
                      ${RECORD_IGNORE:+--ignore "$RECORD_IGNORE"}
                '''
            }
        }
    }
}

// Rollback through Git, the same path as every deploy. TWO commits (author
// BOT_NAME, [skip ci]), in this order:
//   1/2 VERSION into ignoreTags (+ spec.info "rolling back")
//       then WAIT until the LIVE ImageUpdater ignores VERSION and the Image
//       Updater has run with it (ci/argocd.sh wait-ignored). Until ArgoCD's
//       app "image-updater" applies the object (up to ~35 s), the Image Updater
//       still allows VERSION: tags written before that would be overwritten
//       with VERSION again. During the wait Git still has VERSION as tags, so
//       the Image Updater has nothing to change.
//   2/2 both image tags in values-dev-images.yaml set to the rollback target =
//       the version the Image Updater itself would choose (ci/rollback-target.sh).
//       Why Jenkins writes the tags at all: with a crashing version the old pods
//       keep running, so the Image Updater (v1.5.1) still sees the old version
//       live, finds "nothing to update" and never writes it back. Because
//       Jenkins writes exactly what the Image Updater would choose, the Image
//       Updater agrees and writes nothing (confirmed live, docs/build-log.md).
//   If the wait times out, 2/2 is written anyway and Git is checked again
//   60 s later: if the Image Updater changed the tags, they are written once more.
// Then: deploy the target with ArgoCD, health check, record the result.
// The build ends FAILED in every case.
def rollback() {
    echo ">>> [Rollback] ${env.VERSION} failed: ${env.FAIL_REASON}"
    env.ROLLBACK_OK = 'false'
    try {
        env.RESULT_TEXT = "FAILED: ${env.VERSION} - rolling back"
        String ignoreCommit = gitWrite('''
            bash ci/gitops.sh record --ignore "$VERSION" \
              --build "#$BUILD_NUMBER version $VERSION" \
              --result "$RESULT_TEXT" \
              --message "ci(jenkins): roll back app-dev 1/2 - ignore $VERSION (deploy failed)"
        ''')
        echo ">>> [Rollback] 1/2 main commit ${ignoreCommit.take(7)}: ${env.VERSION} is in ignoreTags"
        argocd('bash ci/argocd.sh refresh root')

        boolean liveIgnored = true
        try {
            argocd('bash ci/argocd.sh wait-ignored "$VERSION" 90')
        } catch (err) {
            liveIgnored = false
            echo ">>> [Rollback] WARNING: the live ImageUpdater did not confirm ${env.VERSION} in ignoreTags " +
                 "within 90 s - writing the tags anyway; Git is checked again after 60 s"
        }

        String tagsCmd = '''
            bash ci/gitops.sh rollback --failed "$VERSION" \
              --build "#$BUILD_NUMBER version $VERSION" \
              --result "$RESULT_TEXT" \
              --message "ci(jenkins): roll back app-dev 2/2 - image tags back ($VERSION failed)" \
              registry-tags-backend.txt registry-tags-frontend.txt
        '''
        // Output "target|commit|new|author" or "target|commit|none|author" (none =
        // main already had the target, e.g. the Image Updater wrote it first in
        // the text-sort edge case - docs/build-log.md).
        List out = gitWrite(tagsCmd).tokenize('|')
        env.ROLLBACK_VERSION = out[0]
        logTagsCommit('2/2', out)
        echo ">>> [Rollback] (app-dev ran ${env.PREVIOUS_VERSION} before this build)"

        if (!liveIgnored) {
            sleep(time: 60, unit: 'SECONDS')
            String now = gitRead('bash ci/gitops.sh images')
            if (now != "${env.ROLLBACK_VERSION} ${env.ROLLBACK_VERSION}") {
                echo ">>> [Rollback] WARNING: main has the tags '${now}' instead of ${env.ROLLBACK_VERSION} " +
                     "(the Image Updater wrote them back) - writing the rollback tags again, once"
                out = gitWrite(tagsCmd).tokenize('|')
                env.ROLLBACK_VERSION = out[0]
                logTagsCommit('2/2 again', out)
            } else {
                echo ">>> [Rollback] main still has ${env.ROLLBACK_VERSION} after 60 s - nothing written back"
            }
        }

        argocd('bash ci/argocd.sh deploy "$APP" "$ROLLBACK_VERSION" 180')
        container('tools') {
            sh 'bash scripts/smoke-test.sh "$INGRESS_URL" "$ROLLBACK_VERSION"'
        }
        env.RESULT_TEXT = "FAILED: ${env.VERSION} - rolled back to ${env.ROLLBACK_VERSION}"
        recordInGit("ci(jenkins): app-dev rolled back to ${env.ROLLBACK_VERSION} (${env.VERSION} failed)", '')
        env.ROLLBACK_OK = 'true'
        echo ">>> [Rollback] ROLLBACK SUCCEEDED: app-dev runs ${env.ROLLBACK_VERSION} again and passed the health check"
        // Same as the success path: the root app applies the recorded result now,
        // so the Application shows it when the build ends. A delay here does
        // not undo the rollback - only a warning.
        try {
            argocd('bash ci/argocd.sh refresh root && ' +
                   'bash ci/argocd.sh wait-info "$APP" "Pipeline result" "$RESULT_TEXT" 90')
        } catch (err) {
            echo ">>> [Rollback] WARNING: app-dev spec.info does not show the result yet (${err.getMessage()})"
        }
    } catch (err) {
        echo ">>> [Rollback] ROLLBACK FAILED: ${err.getMessage()}"
    }
    currentBuild.description = "${env.VERSION} FAILED (${env.FAIL_REASON}) - " +
        (env.ROLLBACK_OK == 'true' ? "rolled back to ${env.ROLLBACK_VERSION}" : 'rollback FAILED')
    error("Version ${env.VERSION} failed: ${env.FAIL_REASON}. " +
          (env.ROLLBACK_OK == 'true' ? "Automatic rollback to ${env.ROLLBACK_VERSION} succeeded." : 'Automatic rollback FAILED.'))
}

// logTagsCommit(label, [target, commit, new|none, author]): say who set the tags.
def logTagsCommit(String label, List out) {
    if (out[2] == 'new') {
        echo ">>> [Rollback] ${label} main commit ${out[1]}: image tags = ${out[0]}"
    } else {
        echo ">>> [Rollback] ${label}: no commit needed - main already has ${out[0]} " +
             "(commit ${out[1]} by ${out[3]})"
    }
}

// gitWrite(script) / gitRead(script): run ci/gitops.sh in the tools container
// with the write token / the read-only token; returns its stdout (trimmed).
def gitWrite(String script) {
    container('tools') {
        withCredentials([usernamePassword(credentialsId: 'gitea-write',
                usernameVariable: 'GIT_USERNAME', passwordVariable: 'GIT_PASSWORD')]) {
            return sh(script: script, returnStdout: true).trim()
        }
    }
}

def gitRead(String script) {
    container('tools') {
        withCredentials([usernamePassword(credentialsId: 'gitea',
                usernameVariable: 'GIT_USERNAME', passwordVariable: 'GIT_PASSWORD')]) {
            return sh(script: script, returnStdout: true).trim()
        }
    }
}

// Post the result to Slack. A missing credential or a Slack outage never fails the build.
def notifySlack(String status, String text) {
    try {
        container('tools') {
            withCredentials([string(credentialsId: 'slack-webhook', variable: 'SLACK_WEBHOOK_URL')]) {
                withEnv(["NOTIFY_STATUS=${status}", "NOTIFY_TEXT=${text}"]) {
                    sh 'bash ci/notify.sh'
                }
            }
        }
    } catch (err) {
        echo "Slack notification skipped: ${err.getMessage()}"
    }
}
