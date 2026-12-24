# Terraform variables for running terraform/rgw-oidc against the Standalone RGW
# deployed on Kind (exposed on http://127.0.0.1:7480 via NodePort 30480).
#
# Usage:
#   export RADOSGW_ACCESS_KEY="$(kubectl --context kind-ceph-konflux get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
#   export RADOSGW_SECRET_KEY="$(kubectl --context kind-ceph-konflux get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"
#   terraform -chdir=terraform/rgw-oidc init
#   terraform -chdir=terraform/rgw-oidc apply \
#     -var-file=../konflux-operator/examples/kind/rgw-oidc.tfvars

rgw_endpoint = "http://127.0.0.1:7480"

# Matches apiServer.extraArgs.service-account-issuer in kind-config.yaml.
konflux_oidc_issuer_url = "https://kubernetes.default.svc"
oidc_audience           = "ceph-rgw-sts"

# Placeholder SHA-1 thumbprint (required by IAM API; TLS thumbprint verification
# is disabled on dev Standalone RGW via dev_rgw_verify_jwks_tls = false because
# Kind's kubernetes.default.svc uses a self-signed CA).
oidc_thumbprints = ["0000000000000000000000000000000000000000"]

managed_namespace          = "ceph-release-tenant"
staging_service_account    = "ceph-release-sa"
production_service_account = "ceph-release-sa"

bucket_name          = "ceph-packages"
staging_prefix       = "staging"
production_prefix    = "releases"
ci_prefix            = "ci"
ci_expiration_days   = 7
public_read_packages = true
max_session_duration = 3600
