# Terraform variables for running terraform/konflux-operator on the local Kind
# cluster created from ./kind-config.yaml.
#
# Usage:
#   terraform -chdir=terraform/konflux-operator init
#   terraform -chdir=terraform/konflux-operator apply \
#     -var-file=examples/kind/konflux.tfvars

kubeconfig_path    = "~/.kube/config"
kubeconfig_context = "kind-ceph-konflux"

konflux_version = "v0.2.2"

# Install all upstream prerequisites on vanilla Kind.
install_cert_manager         = true
install_trust_manager        = true
install_prometheus_crds      = false # disabled alongside component metrics to save RAM
install_tekton               = true
configure_tekton_chains_rbac = true

# Expose Konflux UI on https://localhost:9443 via NodePort 30011.
ui_exposure_mode = "nodeport"
ui_node_port     = 30011

# Lean single-replica dev profile for laptops/workstations.
konflux_environment          = "development"
konflux_visibility           = "public"
ui_proxy_replicas            = 1
build_service_replicas       = 1
integration_service_replicas = 1
release_service_replicas     = 1
enable_image_controller      = false
enable_internal_registry     = true
enable_default_tenant        = true
enable_component_metrics     = false

# Ceph tenant & managed namespaces + OIDC discovery RBAC for Standalone RGW STS.
create_ceph_namespaces     = true
tenant_namespace           = "ceph-tenant"
managed_namespace          = "ceph-release-tenant"
enable_oidc_discovery_rbac = true

# Standalone PV-backed Ceph RGW (icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10)
# with STS/OIDC enabled and exposed on http://127.0.0.1:7480 via NodePort 30480.
dev_standalone_rgw         = true
dev_rgw_enable_sts         = true
dev_rgw_verify_jwks_tls    = false # Kind API server uses a self-signed CA
dev_rgw_storage_size       = "10Gi"
dev_rgw_service_type       = "NodePort"
dev_rgw_node_port          = 30480
dev_rgw_bucket_name        = "ceph-packages"
dev_rgw_ci_expiration_days = 7
