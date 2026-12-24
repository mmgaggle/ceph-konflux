variable "rgw_endpoint" {
  description = "Ceph RGW HTTPS/HTTP endpoint URL (e.g. https://rgw.example.com). Can also be provided via RADOSGW_ENDPOINT."
  type        = string
  default     = null
}

variable "rgw_admin_access_key" {
  description = "Bootstrap RGW admin access key (requires oidc-provider=*, roles=*, buckets=* caps). Prefer RADOSGW_ACCESS_KEY env var."
  type        = string
  sensitive   = true
  default     = null
}

variable "rgw_admin_secret_key" {
  description = "Bootstrap RGW admin secret key. Prefer RADOSGW_SECRET_KEY env var."
  type        = string
  sensitive   = true
  default     = null
}

variable "rgw_ca_certificate_file" {
  description = "Optional path to a custom CA certificate PEM file for verifying the RGW TLS endpoint."
  type        = string
  default     = null
}

variable "rgw_tls_insecure_skip_verify" {
  description = "Skip TLS verification for the RGW endpoint (development/testing only)."
  type        = bool
  default     = false
}

variable "konflux_oidc_issuer_url" {
  description = <<-EOT
    Konflux Kubernetes cluster OIDC issuer URL (exact value of the `iss` claim in
    projected ServiceAccount tokens, obtained via:
    `kubectl get --raw /.well-known/openid-configuration | jq -r .issuer`).
    Must be reachable by Ceph RGW for /.well-known/openid-configuration and JWKS discovery.
  EOT
  type        = string

  validation {
    condition     = can(regex("^https?://", var.konflux_oidc_issuer_url))
    error_message = "konflux_oidc_issuer_url must start with https:// or http://."
  }
}

variable "oidc_audience" {
  description = "Expected JWT `aud` claim (must match the projected serviceAccountToken audience in konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml)."
  type        = string
  default     = "ceph-rgw-sts"
}

variable "oidc_thumbprints" {
  description = <<-EOT
    Optional explicit list of 40-char SHA-1 TLS certificate thumbprints for the
    Konflux OIDC issuer. Leave empty to auto-fetch via the Terraform `tls` provider.
  EOT
  type        = list(string)
  default     = []
}

variable "managed_namespace" {
  description = "Konflux managed release namespace where ReleasePlanAdmission pipelines run."
  type        = string
  default     = "ceph-release-tenant"
}

variable "staging_service_account" {
  description = "Kubernetes ServiceAccount in managed_namespace allowed to assume the staging RGW publisher role."
  type        = string
  default     = "ceph-release-sa"
}

variable "production_service_account" {
  description = "Kubernetes ServiceAccount in managed_namespace allowed to assume the production RGW publisher role."
  type        = string
  default     = "ceph-release-sa"
}

variable "bucket_name" {
  description = "Ceph RGW S3 bucket storing published YUM/DNF and APT Ceph package repositories."
  type        = string
  default     = "ceph-packages"
}

variable "staging_prefix" {
  description = "Bucket prefix for staging package repositories."
  type        = string
  default     = "staging"
}

variable "production_prefix" {
  description = "Bucket prefix for production release package repositories."
  type        = string
  default     = "releases"
}

variable "ci_bucket_name" {
  description = <<-EOT
    Optional dedicated Ceph RGW S3 bucket name for ephemeral CI package builds
    (e.g. "ceph-packages-ci"). Leave null (default) to store CI builds under
    ci_prefix inside bucket_name instead.
  EOT
  type        = string
  default     = null
}

variable "ci_prefix" {
  description = <<-EOT
    Object prefix for ephemeral CI branch package repositories (e.g. ceph/ceph-ci).
    Required when sharing bucket_name; may be "" when using a dedicated ci_bucket_name
    to apply the lifecycle expiration rule to the entire CI bucket.
  EOT
  type        = string
  default     = "ci"
}

variable "ci_expiration_days" {
  description = "Number of days after which ephemeral CI package objects (ci_prefix or dedicated ci_bucket_name) automatically expire."
  type        = number
  default     = 7

  validation {
    condition     = var.ci_expiration_days >= 1
    error_message = "ci_expiration_days must be at least 1 day."
  }
}

variable "public_read_packages" {
  description = "Attach a bucket policy allowing anonymous HTTP GET on staging, production, and CI repo prefixes so DNF/APT/Hermeto can fetch packages."
  type        = bool
  default     = true
}

variable "staging_role_name" {
  description = "Ceph RGW IAM role name assumed by Konflux staging (and CI) package releases."
  type        = string
  default     = "konflux-ceph-pkg-staging"
}

variable "production_role_name" {
  description = "Ceph RGW IAM role name assumed by Konflux production package releases."
  type        = string
  default     = "konflux-ceph-pkg-production"
}

variable "max_session_duration" {
  description = "Maximum STS temporary credential session lifetime in seconds (3600-43200)."
  type        = number
  default     = 3600

  validation {
    condition     = var.max_session_duration >= 3600 && var.max_session_duration <= 43200
    error_message = "max_session_duration must be between 3600 and 43200 seconds."
  }
}

variable "tags" {
  description = "Tags applied to created RGW bucket and IAM roles."
  type        = map(string)
  default = {
    managed_by = "terraform"
    project    = "ceph-konflux"
  }
}
