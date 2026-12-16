# database.hcl - Vault policy "database": what the namespace database may read.
#
# Written into Vault by scripts/vault-init.sh (WSL laptop), together with the
# Kubernetes auth role "database" that hands out this policy - and nothing
# else - to exactly one ServiceAccount: eso-vault in namespace database (the
# identity its SecretStore uses, step 5c).
# Check the format offline: vault policy fmt <copy of this file>
#
# The PostgreSQL cluster needs the password of every environment's database
# role (app_dev, app_staging, app_prod): CloudNativePG sets them in
# PostgreSQL. So this policy may read the three "database" secrets - READ
# only, and nothing else under gitops-galaxy/ (no other keys of an
# environment, no future cicd/ secrets).

path "secret/data/gitops-galaxy/dev/database" {
  capabilities = ["read"]
}

path "secret/data/gitops-galaxy/staging/database" {
  capabilities = ["read"]
}

path "secret/data/gitops-galaxy/prod/database" {
  capabilities = ["read"]
}
