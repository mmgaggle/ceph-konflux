output "konflux_version" {
  description = "Installed Konflux operator release version."
  value       = var.konflux_version
}

output "operator_namespace" {
  description = "Namespace where konflux-operator-controller-manager runs."
  value       = "konflux-operator"
}

output "konflux_cr_name" {
  description = "Name of the cluster-scoped Konflux CR (null if deploy_konflux_cr = false)."
  value       = var.deploy_konflux_cr ? "konflux" : null
}

output "ui_url" {
  description = "Configured Konflux UI URL."
  value       = local.pac_console_url
}

output "tekton_namespace" {
  description = "Namespace where Tekton Pipelines/Chains/Results are configured."
  value       = var.tekton_target_namespace
}

output "chains_signing_mode" {
  description = "Configured Tekton Chains SLSA signing mode ('secret' or 'keyless')."
  value       = var.chains_signing_mode
}

output "chains_certificate_identity" {
  description = "Expected Fulcio SAN URI identity for Conforma keyless verification when chains_signing_mode = 'keyless' (null in 'secret' mode)."
  value       = var.chains_signing_mode == "keyless" ? "https://kubernetes.io/namespaces/${var.tekton_target_namespace}/serviceaccounts/tekton-chains-controller" : null
}

output "tenant_namespace" {
  description = "Created Ceph developer tenant namespace (null if create_ceph_namespaces = false)."
  value       = var.create_ceph_namespaces ? kubernetes_namespace_v1.ceph_tenant[0].metadata[0].name : null
}

output "managed_namespace" {
  description = "Created Ceph managed release namespace (null if create_ceph_namespaces = false)."
  value       = var.create_ceph_namespaces ? kubernetes_namespace_v1.ceph_managed[0].metadata[0].name : null
}

output "oidc_discovery_rbac_enabled" {
  description = "Whether anonymous OIDC discovery RBAC was created for Ceph RGW STS federation."
  value       = var.enable_oidc_discovery_rbac
}

output "dev_rgw_endpoint" {
  description = "Endpoint URL for the standalone dev Ceph RGW (Ingress URL if dev_rgw_ingress_fqdn is set, else internal ClusterIP Service URL; null when dev_standalone_rgw = false)."
  value = var.dev_standalone_rgw ? (
    local.dev_rgw_ingress_enabled ? "${var.ui_tls_cluster_issuer != null ? "https" : "http"}://${var.dev_rgw_ingress_fqdn}" : local.dev_rgw_internal_endpoint
  ) : null
}

output "dev_rgw_internal_endpoint" {
  description = "In-cluster Service URL for the standalone dev Ceph RGW (null when dev_standalone_rgw = false)."
  value       = local.dev_rgw_internal_endpoint
}

output "dev_rgw_bucket_name" {
  description = "Bootstrapped S3 bucket name on the standalone dev Ceph RGW (null when dev_standalone_rgw = false)."
  value       = var.dev_standalone_rgw ? var.dev_rgw_bucket_name : null
}

output "dev_rgw_sts_enabled" {
  description = "Whether Standalone RGW was started with STS/OIDC enabled for keyless federation via terraform/rgw-oidc."
  value       = var.dev_standalone_rgw ? var.dev_rgw_enable_sts : false
}

output "dev_rgw_bootstrap_admin_secret" {
  description = "Namespace/name of the Standalone RGW bootstrap admin credentials Secret (for running terraform/rgw-oidc; null when dev_standalone_rgw = false)."
  value       = var.dev_standalone_rgw ? "${kubernetes_namespace_v1.dev_rgw[0].metadata[0].name}/${kubernetes_secret_v1.dev_rgw_credentials[0].metadata[0].name}" : null
}

output "dev_rgw_credentials_secret" {
  description = "Name of the static fallback credentials Secret in managed_namespace (only populated when dev_standalone_rgw = true and dev_rgw_enable_sts = false)."
  value       = local.dev_rgw_static_mode && var.create_ceph_namespaces ? kubernetes_secret_v1.ceph_managed_dev_rgw_credentials[0].metadata[0].name : null
}
