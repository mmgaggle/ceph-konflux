variable "vault_address" {
  description = "HashiCorp Vault / OpenBao base URL (e.g. https://vault.example.com). Can also be provided via VAULT_ADDR."
  type        = string
  default     = null
}

variable "vault_namespace" {
  description = "Optional Vault Enterprise namespace (null for OSS Vault / OpenBao)."
  type        = string
  default     = null
}

variable "vault_ca_certificate_file" {
  description = "Optional path to a custom CA certificate PEM file for verifying Vault TLS."
  type        = string
  default     = null
}

variable "vault_tls_insecure_skip_verify" {
  description = "Skip TLS verification for the Vault endpoint (development/testing only)."
  type        = bool
  default     = false
}

variable "konflux_oidc_issuer_url" {
  description = <<-EOT
    Konflux Kubernetes cluster OIDC issuer URL (exact `iss` claim in projected
    ServiceAccount tokens, obtained via:
    `kubectl get --raw /.well-known/openid-configuration | jq -r .issuer`).
    Vault verifies projected ServiceAccount JWTs against this cluster's JWKS
    without needing any static Kubernetes TokenReview credentials.
  EOT
  type        = string

  validation {
    condition     = can(regex("^https?://", var.konflux_oidc_issuer_url))
    error_message = "konflux_oidc_issuer_url must start with https:// or http://."
  }
}

variable "oidc_discovery_ca_pem_file" {
  description = "Optional CA certificate PEM file trusted by Vault when fetching Konflux's OIDC discovery / JWKS endpoint (useful for self-hosted clusters)."
  type        = string
  default     = null
}

variable "vault_jwt_audience" {
  description = "Expected JWT `aud` claim (must match the projected serviceAccountToken audience in konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml)."
  type        = string
  default     = "vault"
}

variable "jwt_auth_path" {
  description = "Vault mount path for the Konflux Kubernetes JWT auth backend."
  type        = string
  default     = "jwt-konflux"
}

variable "transit_mount_path" {
  description = "Vault mount path for the dedicated Ceph GPG transit secrets engine."
  type        = string
  default     = "transit-ceph-gpg"
}

variable "managed_namespace" {
  description = "Konflux managed release namespace where ReleasePlanAdmission pipelines run."
  type        = string
  default     = "ceph-release-tenant"
}

variable "staging_service_account" {
  description = "Kubernetes ServiceAccount in managed_namespace allowed to sign with the staging GPG key."
  type        = string
  default     = "ceph-release-sa"
}

variable "production_service_account" {
  description = "Kubernetes ServiceAccount in managed_namespace allowed to sign with the production GPG key."
  type        = string
  default     = "ceph-release-sa"
}

variable "staging_key_name" {
  description = "Vault Transit RSA key name used for signing staging Ceph RPM and APT repositories."
  type        = string
  default     = "ceph-pkg-staging"
}

variable "production_key_name" {
  description = "Vault Transit RSA key name used for signing production Ceph RPM and APT repositories."
  type        = string
  default     = "ceph-pkg-production"
}

variable "staging_role_name" {
  description = "Vault JWT auth role name assumed by Konflux staging package releases."
  type        = string
  default     = "konflux-ceph-gpg-staging"
}

variable "production_role_name" {
  description = "Vault JWT auth role name assumed by Konflux production package releases."
  type        = string
  default     = "konflux-ceph-gpg-production"
}

variable "key_type" {
  description = "Vault Transit RSA key type for OpenPGP signing (rsa-2048, rsa-3072, or rsa-4096)."
  type        = string
  default     = "rsa-4096"

  validation {
    condition     = contains(["rsa-2048", "rsa-3072", "rsa-4096"], var.key_type)
    error_message = "key_type must be one of rsa-2048, rsa-3072, or rsa-4096."
  }
}

variable "token_ttl" {
  description = "Default lifetime (in seconds) of short-lived Vault tokens issued to Konflux release pods."
  type        = number
  default     = 900
}

variable "token_max_ttl" {
  description = "Maximum lifetime (in seconds) of Vault tokens issued to Konflux release pods."
  type        = number
  default     = 3600
}
