# Terraform: Keyless Vault Transit OpenPGP Signing for Konflux

Configures **HashiCorp Vault** (or **OpenBao**) to sign Stage-1 Ceph RPMs (`rpmsign --addsign`) and APT repository metadata (`Release.gpg` + `InRelease`) without ever exporting private key material or storing GPG private keys or Vault tokens in Kubernetes Secrets.

## What This Module Creates

1. **`vault_mount.transit`** (`transit-ceph-gpg`) + non-exportable RSA-4096 signing keys **`ceph-pkg-staging`** and **`ceph-pkg-production`** (`exportable = false`, `deletion_allowed = false`).
2. **`vault_jwt_auth_backend.konflux`** (`auth/jwt-konflux`) — Verifies projected Kubernetes ServiceAccount JWTs directly via the Konflux cluster's OIDC discovery / JWKS endpoint (zero static Kubernetes TokenReview credentials stored in Vault).
3. **Least-privilege Vault policies & JWT roles (`konflux-ceph-gpg-staging`, `konflux-ceph-gpg-production`)** — Pin `bound_subject = system:serviceaccount:<managed_namespace>:<service_account>` and `bound_audiences = ["vault"]`, granting only `read` on the key's public metadata and `update` on `sign/<key>/*`.

## Usage

```bash
cd terraform/vault-gpg
cp terraform.tfvars.example terraform.tfvars
# Set vault_address and konflux_oidc_issuer_url

export VAULT_TOKEN='<bootstrap-admin-token>'
terraform init
terraform plan
terraform apply
```

Then configure `spec.data.rgw.vault` in:
- `konflux/managed/release-plan-admission-packages-rgw-staging.yaml`
- `konflux/managed/release-plan-admission-packages-rgw-production.yaml`

See [docs/vault-gpg-signing.md](../../docs/vault-gpg-signing.md) for the complete runtime flow and custom CA setup.
