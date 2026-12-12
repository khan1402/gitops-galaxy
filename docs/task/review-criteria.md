Functional
All items must be accepted for the review to pass.

The student can explain how Helm simplifies Kubernetes application deployments by using charts to bundle multiple Kubernetes manifests into a single package.

The student can explain why Helm improves productivity, reduces the complexity in deployments, and enhances scalability.

The student can explain the structure of a Helm chart, including the use of templates and values files for configuration.

The student can explain how ArgoCD implements GitOps principles by using Git as the single source of truth.

The student can explain how ArgoCD manages applications by continuously monitoring and reconciling the desired state with the live state.

The student can explain the importance of Role-Based Access Control (RBAC) in managing permissions for different users and teams.

The database is successfully deployed using a pre-existing Helm chart.

Verify the database deployment status and check that all pods are running correctly.

A Kubernetes job exists and successfully connects to the deployed database.

Verify the job execution log shows successful connection and completion of basic database operations.

Database persistence is properly configured and functional.

Verify data persistence by:

Insert test data
Delete the database pod
Confirm data exists after pod restart.
A custom Helm chart exists with all required components for the application.

Verify the chart contains all necessary manifests (Deployments, Services, ConfigMaps) and successfully deploys both backend and frontend components.

The student can explain how Helm's templating system works, including the use of Go templates to create dynamic Kubernetes manifests.

The Helm chart correctly applies customization through values files.

Verify deployment with different values.yaml configurations:

Change image versions
Modify resource limits
Update environment variables
Confirm changes are applied correctly
Helm rollback functionality is properly implemented and functional.

Verify rollback functionality:

Deploy a broken version.
Execute rollback.
Confirm application returns to previous stable state.
The student can explain Helm lifecycle hooks and their use cases in managing complex deployments.

The student can explain how to manage dependencies in Helm charts, including the use of requirements.yaml or Chart.yaml.

The student can explain the methods for testing Helm charts, including the use of Helm test hooks and the helm test command.

ArgoCD is successfully installed and operational in the Kubernetes cluster.

Verify:

ArgoCD UI is accessible
All ArgoCD components show healthy status
CLI functionality is operational.
The student can explain the architecture of ArgoCD, including its components such as the API server, repository server, application controller, and the UI.

Git repository integration is properly configured and functional.

Verify:

Git credentials are stored securely in Kubernetes Secrets or external secret management.
Repository connection is successful.
ArgoCD can pull from the repository.
Application tracking in ArgoCD is properly configured and functional.

Verify in ArgoCD UI/CLI:

Application status shows as synced.
Health status is good.
Git state matches cluster state.
The student can explain how to create and manage applications in ArgoCD, including the use of Application CRD.

The student can explain how to navigate and use the ArgoCD UI/CLI for monitoring and management operations.

RBAC configuration follows least privilege principle.

Verify RBAC policies:

Users have minimum required permissions
Access is properly restricted by role
No unnecessary privileges are granted.
Sync options are configured to handle resource deletion safely.

Verify:

Remove a resource from Git
Confirm new resources deploy first
Verify deleted resource is removed only after successful deployment.
Continuous reconciliation is properly configured and functional.

Verify drift detection:

Make a manual change in cluster
Confirm ArgoCD detects the drift
Verify automatic correction occurs.
ArgoCD Image Updater is installed and operational.

Verify:

Image Updater pods are running.
Logs show active image checking.
Configuration is properly applied.
Image Updater Git write-back method is properly configured for patch updates.

Verify:

Push image v1.0.1 to registry.
Confirm Git repository is updated.
Verify cluster sync with new image.
Image Updater correctly ignores minor and major updates.

Verify:

Push image v1.1.0 and v2.0.0 to registry.
Confirm Git repository remains unchanged.
Verify cluster maintains current version.
CI/CD pipeline successfully manages the complete deployment workflow

Verify end-to-end workflow:

Code change triggers pipeline.
New Docker image is built and pushed.
Git repository is updated.
ArgoCD syncs changes to cluster.
ArgoCD Application resource management is integrated into the CI/CD pipeline.

Verify pipeline can create/update ArgoCD Application resources correctly.

Rollback mechanism is properly implemented and functional.

Verify:

Deploy a broken version.
Confirm pipeline detects failure.
Verify automatic rollback to previous stable version.
Documentation includes all required components.

Verify presence of:

Complete project overview.
Detailed setup instructions.
Comprehensive usage guide.
Directory structure follows standard conventions.

Verify:

Logical organization of ArgoCD files.
Proper Helm chart structure.
Clear separation of concerns.
Helm charts adhere to best practices.

Verify:

Chart.yaml exists and is properly configured.
values.yaml contains all configurable parameters.
Templates follow naming conventions.
Directory structure matches Helm standards.
Code meets quality standards.

Verify:

Proper commenting.
Consistent formatting.
Following language-specific best practices.
Quality
Score each item. Scores add to the task's points and don't block the review.

The student can explain the benefits of external secret management over Kubernetes Secrets.

External secret management integration is properly configured and functional.

Verify:

Secrets are stored in external system.
Kubernetes successfully retrieves secrets.
Authentication method is properly configured.
Multi-environment CI/CD pipeline is properly configured and functional

Verify:

Each environment has isolated namespace.
Environment-specific configs are correctly applied.
Deployments succeed in all environments.
Promotion process is properly implemented and functional.

Verify:

Changes pass tests before promotion.
Failed deployments do not promote.
Successful promotion flows through all environments.
Additional technologies, security enhancements, and/or features are implemented and functional beyond core requirements.