# -----------------------------------------------------------------------------
# Kubernetes Cluster Connection
# -----------------------------------------------------------------------------

variable "kubeconfig_path" {
  description = "Path to the kubeconfig file targeting the Konflux Kubernetes cluster (null uses KUBECONFIG / in-cluster config)."
  type        = string
  default     = "~/.kube/config"
}

variable "kubeconfig_context" {
  description = "Optional kubeconfig context name to target (null uses current-context)."
  type        = string
  default     = null
}

# -----------------------------------------------------------------------------
# Konflux Operator Release
# -----------------------------------------------------------------------------

variable "konflux_version" {
  description = "Release tag of konflux-ci/konflux-ci to install (e.g. v0.2.2)."
  type        = string
  default     = "v0.2.2"
}

variable "konflux_install_manifest_url" {
  description = "Optional override URL for the Konflux operator install.yaml bundle. Defaults to the GitHub release asset for konflux_version."
  type        = string
  default     = null
}

variable "konflux_install_manifest_file" {
  description = "Optional local path to a pre-downloaded Konflux operator install.yaml (for air-gapped environments; overrides konflux_install_manifest_url)."
  type        = string
  default     = null
}

variable "deploy_konflux_cr" {
  description = "Create and reconcile the cluster-scoped Konflux CR (metadata.name = 'konflux') after installing the operator."
  type        = bool
  default     = true
}

# -----------------------------------------------------------------------------
# Cluster Prerequisites (individually toggleable for OpenShift / pre-provisioned clusters)
# -----------------------------------------------------------------------------

variable "install_cert_manager" {
  description = "Install cert-manager via the official Jetstack Helm chart (set false if already installed, e.g. on OpenShift)."
  type        = bool
  default     = true
}

variable "cert_manager_version" {
  description = "Jetstack cert-manager Helm chart version."
  type        = string
  default     = "v1.21.4"
}

variable "install_trust_manager" {
  description = "Install trust-manager via the official Jetstack Helm chart (required when enable_internal_registry = true or distributing custom CA bundles)."
  type        = bool
  default     = true
}

variable "trust_manager_version" {
  description = "Jetstack trust-manager Helm chart version."
  type        = string
  default     = "v0.24.0"
}

variable "install_prometheus_crds" {
  description = "Install the Prometheus Operator ServiceMonitor CRD (required when enable_component_metrics = true and kube-prometheus-stack is not installed)."
  type        = bool
  default     = true
}

variable "install_tekton" {
  description = "Install upstream Tekton Operator + TektonConfig (Pipelines, Triggers, Chains, Results, Pipelines-as-Code). Set false if OpenShift Pipelines or Tekton is already installed."
  type        = bool
  default     = true
}

variable "tekton_operator_version" {
  description = "Upstream tektoncd/operator release version."
  type        = string
  default     = "v0.81.1"
}

variable "tekton_target_namespace" {
  description = "Target namespace for Tekton Pipelines/Chains/Results (tekton-pipelines on vanilla Kubernetes; openshift-pipelines on OpenShift)."
  type        = string
  default     = "tekton-pipelines"
}

variable "configure_tekton_chains_rbac" {
  description = "Bootstrap Tekton Chains cosign signing-secrets keypair and public-key Secret when chains_signing_mode = 'secret' (ignored in 'keyless' mode)."
  type        = bool
  default     = true
}

variable "chains_signing_mode" {
  description = <<-EOT
    Tekton Chains SLSA attestation signing mode:
      - 'secret'  : traditional cluster cosign keypair Secret (default; works offline / on local Kind without Fulcio/Rekor).
      - 'keyless' : Sigstore keyless signing via Fulcio + Rekor + OIDC (eliminates signing-secrets from etcd).
  EOT
  type        = string
  default     = "secret"

  validation {
    condition     = contains(["secret", "keyless"], var.chains_signing_mode)
    error_message = "chains_signing_mode must be 'secret' or 'keyless'."
  }
}

variable "chains_fulcio_address" {
  description = "Fulcio CA URL used when chains_signing_mode = 'keyless' (public Sigstore or private RHTAS/Fulcio)."
  type        = string
  default     = "https://fulcio.sigstore.dev"
}

variable "chains_fulcio_issuer" {
  description = "Optional OIDC issuer URL passed to Tekton Chains signers.x509.fulcio.issuer when chains_signing_mode = 'keyless' (null lets Fulcio derive from the token)."
  type        = string
  default     = null
}

variable "chains_fulcio_provider" {
  description = "Tekton Chains OIDC token provider in keyless mode: 'filesystem' (projected K8s ServiceAccount JWT), 'spiffe', 'google', or 'github'."
  type        = string
  default     = "filesystem"

  validation {
    condition     = contains(["filesystem", "spiffe", "google", "github"], var.chains_fulcio_provider)
    error_message = "chains_fulcio_provider must be one of 'filesystem', 'spiffe', 'google', or 'github'."
  }
}

variable "chains_oidc_audience" {
  description = "Projected Kubernetes ServiceAccount token audience mounted on tekton-chains-controller when chains_signing_mode = 'keyless' and chains_fulcio_provider = 'filesystem'."
  type        = string
  default     = "sigstore"
}

variable "chains_rekor_url" {
  description = "Rekor transparency log URL used when chains_signing_mode = 'keyless' (public Sigstore or private RHTAS/Rekor)."
  type        = string
  default     = "https://rekor.sigstore.dev"
}

variable "chains_tuf_mirror_url" {
  description = "Optional custom TUF mirror URL for private Sigstore / RHTAS deployments (null uses public Sigstore TUF root)."
  type        = string
  default     = null
}

variable "pac_application_name" {
  description = "Application name displayed in GitHub checks by Pipelines-as-Code."
  type        = string
  default     = "Ceph Konflux"
}

# -----------------------------------------------------------------------------
# Konflux UI & Dex Authentication
# -----------------------------------------------------------------------------

variable "ui_exposure_mode" {
  description = "How to expose the Konflux UI: 'ingress' (recommended for production K8s/OpenShift) or 'nodeport' (for local Kind/dev clusters)."
  type        = string
  default     = "ingress"

  validation {
    condition     = contains(["ingress", "nodeport"], var.ui_exposure_mode)
    error_message = "ui_exposure_mode must be 'ingress' or 'nodeport'."
  }
}

variable "ui_fqdn" {
  description = "Public FQDN for Konflux UI and Dex callbacks (e.g. konflux.example.com). Required when ui_exposure_mode = 'ingress'."
  type        = string
  default     = "konflux.example.com"
}

variable "ui_ingress_class" {
  description = "Kubernetes IngressClass name when ui_exposure_mode = 'ingress' (e.g. nginx; set null on OpenShift/default IngressClass)."
  type        = string
  default     = "nginx"
}

variable "ui_tls_cluster_issuer" {
  description = "Optional cert-manager ClusterIssuer annotation for the UI Ingress TLS certificate (e.g. letsencrypt-prod)."
  type        = string
  default     = null
}

variable "ui_tls_secret_name" {
  description = "TLS Secret name for the Konflux UI Ingress."
  type        = string
  default     = "konflux-ui-tls"
}

variable "ui_ingress_annotations" {
  description = "Additional annotations to apply to the Konflux UI Ingress."
  type        = map(string)
  default     = {}
}

variable "ui_node_port" {
  description = "HTTPS NodePort used when ui_exposure_mode = 'nodeport' (30000-32767)."
  type        = number
  default     = 30011

  validation {
    condition     = var.ui_node_port >= 30000 && var.ui_node_port <= 32767
    error_message = "ui_node_port must be in the Kubernetes NodePort range (30000-32767)."
  }
}

variable "github_client_id" {
  description = "Optional GitHub OAuth App Client ID for Konflux UI Dex login (creates github-client Secret in konflux-ui)."
  type        = string
  default     = null
}

variable "github_client_secret" {
  description = "Optional GitHub OAuth App Client Secret for Konflux UI Dex login. Prefer TF_VAR_github_client_secret env var."
  type        = string
  sensitive   = true
  default     = null
}

variable "github_allowed_orgs" {
  description = "Optional list of GitHub organizations allowed to authenticate via Dex (e.g. ['ceph', 'mmgaggle']). Empty allows any GitHub user."
  type        = list(string)
  default     = []
}

# -----------------------------------------------------------------------------
# Konflux Core Component Tuning & Feature Flags
# -----------------------------------------------------------------------------

variable "konflux_environment" {
  description = "Konflux info publicInfo.environment ('development', 'staging', or 'production')."
  type        = string
  default     = "production"

  validation {
    condition     = contains(["development", "staging", "production"], var.konflux_environment)
    error_message = "konflux_environment must be 'development', 'staging', or 'production'."
  }
}

variable "konflux_visibility" {
  description = "Konflux info publicInfo.visibility ('public' or 'private')."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.konflux_visibility)
    error_message = "konflux_visibility must be 'public' or 'private'."
  }
}

variable "ui_proxy_replicas" {
  description = "Replica count for the Konflux UI reverse proxy."
  type        = number
  default     = 2
}

variable "build_service_replicas" {
  description = "Replica count for build-service controller manager."
  type        = number
  default     = 1
}

variable "integration_service_replicas" {
  description = "Replica count for integration-service controller manager."
  type        = number
  default     = 1
}

variable "release_service_replicas" {
  description = "Replica count for release-service controller manager."
  type        = number
  default     = 1
}

variable "enable_image_controller" {
  description = "Deploy Konflux image-controller (for automated Quay ImageRepository robot provisioning)."
  type        = bool
  default     = true
}

variable "enable_internal_registry" {
  description = "Deploy Konflux internal OCI registry (requires trust-manager; typically false when using Quay)."
  type        = bool
  default     = false
}

variable "enable_default_tenant" {
  description = "Create Konflux's shared 'default-tenant' namespace (false recommended for production multi-tenant clusters)."
  type        = bool
  default     = false
}

variable "create_cluster_issuer" {
  description = "Let the Konflux operator create its self-signed cert-manager ClusterIssuer."
  type        = bool
  default     = true
}

variable "enable_component_metrics" {
  description = "Deploy Prometheus ServiceMonitor scrape resources for Konflux components (requires Prometheus CRDs)."
  type        = bool
  default     = true
}

variable "skip_default_conforma_policies" {
  description = "Set spec.enterpriseContract.skipPolicies = true if managing all EnterpriseContractPolicy CRs externally."
  type        = bool
  default     = false
}

variable "konflux_extra_spec" {
  description = "Optional extra map merged at top level into the Konflux CR spec for advanced overrides."
  type        = any
  default     = {}
}

# -----------------------------------------------------------------------------
# Ceph-Konflux Bootstrap (Namespaces, OIDC Discovery RBAC, RGW CA Bundle)
# -----------------------------------------------------------------------------

variable "create_ceph_namespaces" {
  description = "Create the Ceph developer tenant and managed release namespaces with Konflux tenant labels and integration-runner RBAC."
  type        = bool
  default     = true
}

variable "tenant_namespace" {
  description = "Konflux developer tenant namespace for Ceph Stage-1 and Stage-2 Applications."
  type        = string
  default     = "ceph-tenant"
}

variable "managed_namespace" {
  description = "Konflux managed release namespace for ReleasePlanAdmissions and Ceph RGW package publishing."
  type        = string
  default     = "ceph-release-tenant"
}

variable "tenant_maintainer_groups" {
  description = "Optional OIDC/RBAC groups granted konflux-maintainer-user-actions in tenant_namespace."
  type        = list(string)
  default     = []
}

variable "enable_oidc_discovery_rbac" {
  description = "Grant system:unauthenticated access to system:service-account-issuer-discovery so Ceph RGW can fetch /.well-known/openid-configuration and JWKS for keyless STS federation."
  type        = bool
  default     = false
}

variable "rgw_ca_certificate_file" {
  description = "Optional path to a custom Ceph RGW CA certificate PEM file; if provided, creates the ceph-rgw-ca-bundle ConfigMap in managed_namespace."
  type        = string
  default     = null
}

# -----------------------------------------------------------------------------
# Development Standalone Ceph RGW (PV-backed dbstore + posix, no MON/OSD cluster)
# -----------------------------------------------------------------------------

variable "dev_standalone_rgw" {
  description = <<-EOT
    Development flag: deploy a single-replica Standalone Ceph RGW
    (icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10 — RADOS-less POSIX backend)
    backed by a PersistentVolumeClaim with STS/OIDC enabled by default
    (dev_rgw_enable_sts = true), ready for keyless federation via
    terraform/rgw-oidc without a MON/OSD cluster.
  EOT
  type        = bool
  default     = false
}

variable "dev_rgw_enable_sts" {
  description = <<-EOT
    Enable Ceph RGW STS (rgw_s3_auth_use_sts = true + random 16-hex rgw_sts_key)
    and grant bootstrap admin caps (oidc-provider=*, roles=*, buckets=*, users=*)
    on Standalone RGW so you can run terraform/rgw-oidc directly against it for
    full keyless OIDC STS testing (zero static Secrets in managed_namespace).
    Set false to skip terraform/rgw-oidc and instead auto-bootstrap the bucket
    and static ceph-rgw-s3-credentials Secret in managed_namespace.
  EOT
  type        = bool
  default     = true
}

variable "dev_rgw_verify_jwks_tls" {
  description = "Set rgw_enable_jwks_url_verification on Standalone RGW (true for HTTPS OIDC issuers with trusted certs; set false only for local HTTP or self-signed dev OIDC issuers)."
  type        = bool
  default     = true
}

variable "dev_rgw_namespace" {
  description = "Kubernetes namespace for the standalone dev Ceph RGW Deployment and PVC."
  type        = string
  default     = "ceph-rgw-dev"
}

variable "dev_rgw_image" {
  description = "Standalone Ceph RGW container image (public multi-arch amd64/arm64/ppc64le/s390x image from IBM Container Registry)."
  type        = string
  default     = "icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10:v9.9.2"
}

variable "dev_rgw_storage_size" {
  description = "PersistentVolumeClaim size for the standalone dev RGW PVC (POSIX objects + LMDB caches + SQLite metadata)."
  type        = string
  default     = "20Gi"
}

variable "dev_rgw_storage_class" {
  description = "Optional StorageClass name for the standalone dev RGW PVC (null uses the cluster default StorageClass)."
  type        = string
  default     = null
}

variable "dev_rgw_user_quota_max_size" {
  description = "Optional total S3 quota size enforced by Standalone RGW for the dev user (e.g. '18G'; null disables quota)."
  type        = string
  default     = null
}

variable "dev_rgw_bucket_name" {
  description = "S3 bucket name created automatically on the standalone dev RGW."
  type        = string
  default     = "ceph-packages"
}

variable "dev_rgw_ci_expiration_days" {
  description = "Lifecycle expiration period (in days) for the ci/ prefix on the standalone dev RGW bucket."
  type        = number
  default     = 7

  validation {
    condition     = var.dev_rgw_ci_expiration_days >= 1
    error_message = "dev_rgw_ci_expiration_days must be at least 1 day."
  }
}

variable "dev_rgw_public_read" {
  description = "Attach an anonymous public-read bucket policy to staging/*, releases/*, and ci/* on the standalone dev RGW."
  type        = bool
  default     = true
}

variable "dev_rgw_access_key" {
  description = "Optional S3 access key for the standalone dev RGW admin user (auto-generated when null)."
  type        = string
  sensitive   = true
  default     = null
}

variable "dev_rgw_secret_key" {
  description = "Optional S3 secret key for the standalone dev RGW admin user (auto-generated when null)."
  type        = string
  sensitive   = true
  default     = null
}

variable "dev_rgw_ingress_fqdn" {
  description = "Optional Ingress FQDN to expose the standalone dev RGW outside the cluster (null keeps it ClusterIP-only)."
  type        = string
  default     = null
}

variable "dev_rgw_ingress_class" {
  description = "Optional IngressClass for the standalone dev RGW Ingress (defaults to ui_ingress_class when null)."
  type        = string
  default     = null
}

variable "dev_rgw_service_type" {
  description = "Kubernetes Service type for Standalone RGW: 'ClusterIP' (default) or 'NodePort' (handy on Kind to map directly to localhost:7480)."
  type        = string
  default     = "ClusterIP"

  validation {
    condition     = contains(["ClusterIP", "NodePort"], var.dev_rgw_service_type)
    error_message = "dev_rgw_service_type must be 'ClusterIP' or 'NodePort'."
  }
}

variable "dev_rgw_node_port" {
  description = "NodePort assigned to Standalone RGW when dev_rgw_service_type = 'NodePort' (30000-32767)."
  type        = number
  default     = 30480

  validation {
    condition     = var.dev_rgw_node_port >= 30000 && var.dev_rgw_node_port <= 32767
    error_message = "dev_rgw_node_port must be in the Kubernetes NodePort range (30000-32767)."
  }
}
