terraform {
  required_version = ">= 1.6.0"

  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.0"
    }
  }
}

# Authenticate Terraform to Vault via VAULT_TOKEN (or VAULT_ADDR / VAULT_NAMESPACE)
# environment variables — never commit Vault admin tokens to Git.
provider "vault" {
  address         = var.vault_address
  namespace       = var.vault_namespace
  ca_cert_file    = var.vault_ca_certificate_file
  skip_tls_verify = var.vault_tls_insecure_skip_verify
}
