locals {
  issuer_url_trimmed = trimsuffix(var.konflux_oidc_issuer_url, "/")
  staging_subject    = "system:serviceaccount:${var.managed_namespace}:${var.staging_service_account}"
  production_subject = "system:serviceaccount:${var.managed_namespace}:${var.production_service_account}"
  oidc_ca_trimmed    = var.oidc_discovery_ca_pem_file != null ? trimspace(var.oidc_discovery_ca_pem_file) : ""
}

# 1. Dedicated Vault Transit secrets engine for non-exportable OpenPGP RSA keys.
resource "vault_mount" "transit" {
  path        = var.transit_mount_path
  type        = "transit"
  description = "Non-exportable RSA signing keys for Konflux Ceph RPM and APT package repositories"
}

resource "vault_transit_secret_backend_key" "staging" {
  backend          = vault_mount.transit.path
  name             = var.staging_key_name
  type             = var.key_type
  exportable       = false
  deletion_allowed = false
}

resource "vault_transit_secret_backend_key" "production" {
  backend          = vault_mount.transit.path
  name             = var.production_key_name
  type             = var.key_type
  exportable       = false
  deletion_allowed = false
}

# 2. Vault JWT auth backend verifying Konflux Kubernetes ServiceAccount JWTs
#    via OIDC discovery / JWKS (requires zero static Kubernetes tokens in Vault).
resource "vault_jwt_auth_backend" "konflux" {
  path                  = var.jwt_auth_path
  type                  = "jwt"
  description           = "OIDC/JWKS authentication for Konflux managed release ServiceAccounts"
  oidc_discovery_url    = local.issuer_url_trimmed
  oidc_discovery_ca_pem = local.oidc_ca_trimmed != "" ? file(local.oidc_ca_trimmed) : null
  bound_issuer          = local.issuer_url_trimmed
}

# 3. Least-privilege Vault policies: read public key metadata + sign ONLY.
resource "vault_policy" "staging_sign" {
  name = "${var.staging_role_name}-policy"

  policy = <<-HCL
    path "${vault_mount.transit.path}/keys/${vault_transit_secret_backend_key.staging.name}" {
      capabilities = ["read"]
    }

    path "${vault_mount.transit.path}/sign/${vault_transit_secret_backend_key.staging.name}" {
      capabilities = ["update"]
    }

    path "${vault_mount.transit.path}/sign/${vault_transit_secret_backend_key.staging.name}/*" {
      capabilities = ["update"]
    }
  HCL
}

resource "vault_policy" "production_sign" {
  name = "${var.production_role_name}-policy"

  policy = <<-HCL
    path "${vault_mount.transit.path}/keys/${vault_transit_secret_backend_key.production.name}" {
      capabilities = ["read"]
    }

    path "${vault_mount.transit.path}/sign/${vault_transit_secret_backend_key.production.name}" {
      capabilities = ["update"]
    }

    path "${vault_mount.transit.path}/sign/${vault_transit_secret_backend_key.production.name}/*" {
      capabilities = ["update"]
    }
  HCL
}

# 4. Vault JWT roles pinning exact ServiceAccount `sub` and `aud` claims.
resource "vault_jwt_auth_backend_role" "staging" {
  backend         = vault_jwt_auth_backend.konflux.path
  role_name       = var.staging_role_name
  role_type       = "jwt"
  user_claim      = "sub"
  bound_audiences = [var.vault_jwt_audience]
  bound_subject   = local.staging_subject
  token_policies  = [vault_policy.staging_sign.name]
  token_ttl       = var.token_ttl
  token_max_ttl   = var.token_max_ttl
}

resource "vault_jwt_auth_backend_role" "production" {
  backend         = vault_jwt_auth_backend.konflux.path
  role_name       = var.production_role_name
  role_type       = "jwt"
  user_claim      = "sub"
  bound_audiences = [var.vault_jwt_audience]
  bound_subject   = local.production_subject
  token_policies  = [vault_policy.production_sign.name]
  token_ttl       = var.token_ttl
  token_max_ttl   = var.token_max_ttl
}
