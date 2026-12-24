# Terraform: Ceph RGW IAM/STS OIDC Federation for Konflux

Provisions keyless **STS `AssumeRoleWithWebIdentity`** authentication between the Konflux Kubernetes cluster and Ceph RGW using the [`fitbeard/radosgw`](https://registry.terraform.io/providers/fitbeard/radosgw/latest) Terraform provider—eliminating static `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` Secrets in Konflux.

## What This Module Creates

1. **`radosgw_iam_openid_connect_provider.konflux`** — Registers the Konflux Kubernetes OIDC issuer (`iss`), allowed audience (`ceph-rgw-sts`), and SHA-1 TLS certificate thumbprint (auto-fetched via `data.tls_certificate` unless pinned in `oidc_thumbprints`).
2. **`radosgw_s3_bucket.packages`** (and optional dedicated **`radosgw_s3_bucket.ci`** when `ci_bucket_name` is set) with optional public-read bucket policies, **7-day lifecycle expiration** (`ci_expiration_days = 7`) on the `ci/` prefix or dedicated CI bucket, and 7-day incomplete multipart upload cleanup.
3. **`radosgw_iam_role.konflux_staging`** + inline policy — Assumes via OIDC only when `sub == system:serviceaccount:<managed_namespace>:<staging_service_account>` and `aud == ceph-rgw-sts`; scoped to `staging/*` and `ci/*`.
4. **`radosgw_iam_role.konflux_production`** + inline policy — Assumes via OIDC only for `<production_service_account>`; strictly scoped to `releases/*`.

## Prerequisites

### 1. Enable STS on Your Ceph RGW Cluster

```bash
ceph config set global rgw_s3_auth_use_sts true
ceph config set global rgw_sts_key "$(openssl rand -hex 8)"
# Restart RGW daemons (or cephadm orch redeploy rgw.<service>)
```

### 2. Grant Bootstrap Admin Caps for Running Terraform

The bootstrap user running `terraform apply` needs `oidc-provider`, `roles`, and `buckets` caps (never stored in Konflux):

```bash
radosgw-admin caps add --uid=tf-admin --caps="oidc-provider=*;roles=*;buckets=*"
```

### 3. Find Your Konflux Cluster's OIDC Issuer URL

```bash
kubectl get --raw /.well-known/openid-configuration | jq -r '.issuer'
```

Ceph RGW must be able to reach `<issuer>/.well-known/openid-configuration` and its `jwks_uri` over HTTPS. On self-hosted clusters where OIDC discovery requires anonymous RBAC, see [k8s-oidc-discovery-rbac.yaml](k8s-oidc-discovery-rbac.yaml).

## Usage

```bash
cd terraform/rgw-oidc
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with your rgw_endpoint and konflux_oidc_issuer_url

export RADOSGW_ACCESS_KEY="<bootstrap-admin-access-key>"
export RADOSGW_SECRET_KEY="<bootstrap-admin-secret-key>"

terraform init
terraform plan
terraform apply
```

Copy the resulting `staging_role_arn` and `production_role_arn` outputs into:
- `konflux/managed/release-plan-admission-packages-rgw-staging.yaml` (`spec.data.rgw.roleArn`)
- `konflux/managed/release-plan-admission-packages-rgw-production.yaml` (`spec.data.rgw.roleArn`)

## How Konflux Authenticates at Runtime (Zero Static Secrets)

1. `konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml` mounts a projected Kubernetes ServiceAccount JWT (`audience: ceph-rgw-sts`, `expirationSeconds: 3600`) at `/var/run/secrets/rgw-oidc/token`.
2. The `publish-to-rgw` step calls `aws --endpoint-url <rgw> --no-sign-request sts assume-role-with-web-identity` with `spec.data.rgw.roleArn` and the projected token file.
3. Ceph RGW verifies the JWT signature against the Konflux cluster's JWKS, validates `sub` + `aud` against the role's trust policy, and issues short-lived STS credentials (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`) scoped only to that release's bucket prefix.

## Notes & Troubleshooting

- **Ceph version & Kubernetes JWKS:** Kubernetes `/openid/v1/jwks` serves bare RSA keys (`n`/`e`, `RS256`) without `x5c` certificate chains; Ceph Squid (19.2+) and Tentacle (20.2+) support bare RSA JWKS verification natively in `rgw_rest_sts.cc`.
- **Thumbprint verification when `jwks_uri` differs from `issuer`:** When `rgw_enable_jwks_url_verification` is enabled, RGW checks the SHA-1 thumbprint of the top CA certificate presented by the `jwks_uri` host. If your cluster hosts `jwks_uri` on a different domain than `konflux_oidc_issuer_url`, pass that host's root CA SHA-1 thumbprint explicitly via `oidc_thumbprints`.
- **Separate Staging/Production ServiceAccounts:** By default both roles trust `ceph-release-tenant:ceph-release-sa` (matching `konflux/managed/serviceaccount.yaml`). For stricter isolation between staging and production RPAs, create a dedicated `ceph-release-prod-sa` ServiceAccount, reference it in `release-plan-admission-packages-rgw-production.yaml`, and set `production_service_account = "ceph-release-prod-sa"`.
