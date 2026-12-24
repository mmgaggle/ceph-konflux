output "oidc_provider_arn" {
  description = "ARN of the registered Konflux Kubernetes OIDC provider in Ceph RGW."
  value       = radosgw_iam_openid_connect_provider.konflux.arn
}

output "oidc_thumbprints" {
  description = "SHA-1 TLS certificate thumbprints registered on the RGW OIDC provider."
  value       = local.thumbprints
}

output "bucket_name" {
  description = "Ceph RGW S3 bucket name for published Ceph package repositories."
  value       = radosgw_s3_bucket.packages.bucket
}

output "ci_bucket_name" {
  description = "Ceph RGW S3 bucket name hosting ephemeral CI packages (dedicated ci_bucket_name if set, otherwise bucket_name)."
  value       = local.separate_ci_bucket ? radosgw_s3_bucket.ci[0].bucket : radosgw_s3_bucket.packages.bucket
}

output "ci_expiration_days" {
  description = "Lifecycle expiration period (in days) applied to ephemeral CI packages."
  value       = var.ci_expiration_days
}

output "staging_role_arn" {
  description = "IAM Role ARN to place in konflux/managed/release-plan-admission-packages-rgw-staging.yaml (spec.data.rgw.roleArn)."
  value       = radosgw_iam_role.konflux_staging.arn
}

output "production_role_arn" {
  description = "IAM Role ARN to place in konflux/managed/release-plan-admission-packages-rgw-production.yaml (spec.data.rgw.roleArn)."
  value       = radosgw_iam_role.konflux_production.arn
}

output "staging_subject" {
  description = "Kubernetes ServiceAccount subject pinned in the staging role trust policy."
  value       = local.staging_subject
}

output "production_subject" {
  description = "Kubernetes ServiceAccount subject pinned in the production role trust policy."
  value       = local.production_subject
}
