output "jwt_auth_path" {
  description = "Vault JWT auth mount path to place in spec.data.rgw.vault.authMount."
  value       = vault_jwt_auth_backend.konflux.path
}

output "transit_mount_path" {
  description = "Vault Transit mount path to place in spec.data.rgw.vault.transitMount."
  value       = vault_mount.transit.path
}

output "staging_role_name" {
  description = "Vault JWT role name for staging releases (spec.data.rgw.vault.role)."
  value       = vault_jwt_auth_backend_role.staging.role_name
}

output "production_role_name" {
  description = "Vault JWT role name for production releases (spec.data.rgw.vault.role)."
  value       = vault_jwt_auth_backend_role.production.role_name
}

output "staging_key_name" {
  description = "Vault Transit signing key name for staging releases (spec.data.rgw.vault.keyName)."
  value       = vault_transit_secret_backend_key.staging.name
}

output "production_key_name" {
  description = "Vault Transit signing key name for production releases (spec.data.rgw.vault.keyName)."
  value       = vault_transit_secret_backend_key.production.name
}

output "staging_subject" {
  description = "Kubernetes ServiceAccount subject pinned on the staging Vault JWT role."
  value       = local.staging_subject
}

output "production_subject" {
  description = "Kubernetes ServiceAccount subject pinned on the production Vault JWT role."
  value       = local.production_subject
}
