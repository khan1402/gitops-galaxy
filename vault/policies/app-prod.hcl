# app-prod.hcl - Vault policy "app-prod": what the namespace app-prod may read.
#
# Written into Vault by scripts/vault-init.sh (WSL laptop), together with the
# Kubernetes auth role "app-prod" that hands out this policy - and nothing
# else - to exactly one ServiceAccount: eso-vault in namespace app-prod (the
# identity its SecretStore uses, step 5d).
# Check the format offline: vault policy fmt <copy of this file>
#
# Least privilege: READ only, and only the prod path. The staging and prod
# paths (and every other path) are denied - Vault denies everything a policy
# does not allow. "secret/data/..." is how the KV version 2 engine at "secret/"
# names the current value of a secret.

path "secret/data/gitops-galaxy/prod/*" {
  capabilities = ["read"]
}
