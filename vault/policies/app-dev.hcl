# app-dev.hcl - Vault policy "app-dev": what the namespace app-dev may read.
#
# Written into Vault by scripts/vault-init.sh (WSL laptop), together with the
# Kubernetes auth role "app-dev" that hands out this policy - and nothing
# else - to exactly one ServiceAccount: eso-vault in namespace app-dev (the
# identity its SecretStore uses, step 5d).
# Check the format offline: vault policy fmt <copy of this file>
#
# Least privilege: READ only, and only the dev path. The staging and prod
# paths (and every other path) are denied - Vault denies everything a policy
# does not allow. "secret/data/..." is how the KV version 2 engine at "secret/"
# names the current value of a secret.

path "secret/data/gitops-galaxy/dev/*" {
  capabilities = ["read"]
}
