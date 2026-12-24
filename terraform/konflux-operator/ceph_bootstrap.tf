# -----------------------------------------------------------------------------
# Ceph-Konflux Tenant & Managed Release Namespace Bootstrap
# -----------------------------------------------------------------------------

resource "kubernetes_namespace_v1" "ceph_tenant" {
  count = var.create_ceph_namespaces ? 1 : 0

  metadata {
    name = var.tenant_namespace
    labels = {
      "konflux-ci.dev/type"          = "tenant"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  depends_on = [kubectl_manifest.konflux]
}

resource "kubernetes_service_account_v1" "ceph_tenant_integration_runner" {
  count = var.create_ceph_namespaces ? 1 : 0

  metadata {
    name      = "konflux-integration-runner"
    namespace = kubernetes_namespace_v1.ceph_tenant[0].metadata[0].name
  }
}

resource "kubernetes_role_binding_v1" "ceph_tenant_integration_runner" {
  count = var.create_ceph_namespaces ? 1 : 0

  metadata {
    name      = "konflux-integration-runner"
    namespace = kubernetes_namespace_v1.ceph_tenant[0].metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "konflux-integration-runner"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.ceph_tenant_integration_runner[0].metadata[0].name
    namespace = kubernetes_namespace_v1.ceph_tenant[0].metadata[0].name
  }
}

resource "kubernetes_role_binding_v1" "ceph_tenant_maintainers" {
  count = var.create_ceph_namespaces && length(var.tenant_maintainer_groups) > 0 ? 1 : 0

  metadata {
    name      = "ceph-konflux-maintainers"
    namespace = kubernetes_namespace_v1.ceph_tenant[0].metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "konflux-maintainer-user-actions"
  }

  dynamic "subject" {
    for_each = toset(var.tenant_maintainer_groups)
    content {
      api_group = "rbac.authorization.k8s.io"
      kind      = "Group"
      name      = subject.value
    }
  }
}

resource "kubernetes_namespace_v1" "ceph_managed" {
  count = var.create_ceph_namespaces ? 1 : 0

  metadata {
    name = var.managed_namespace
    labels = {
      "konflux-ci.dev/type"          = "tenant"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  depends_on = [kubectl_manifest.konflux]
}

# Optional private Ceph RGW TLS CA bundle ConfigMap consumed by
# konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml (rgwCaConfigMap).
resource "kubernetes_config_map_v1" "ceph_rgw_ca_bundle" {
  count = var.create_ceph_namespaces && (var.rgw_ca_certificate_file != null ? trimspace(var.rgw_ca_certificate_file) : "") != "" ? 1 : 0

  metadata {
    name      = "ceph-rgw-ca-bundle"
    namespace = kubernetes_namespace_v1.ceph_managed[0].metadata[0].name
  }

  data = {
    "ca-bundle.crt" = file(var.rgw_ca_certificate_file)
  }
}

# Optional OIDC discovery RBAC for self-hosted Kubernetes clusters so Ceph RGW
# can fetch /.well-known/openid-configuration and /openid/v1/jwks during STS
# AssumeRoleWithWebIdentity without bearer credentials.
resource "kubernetes_cluster_role_binding_v1" "oidc_issuer_discovery" {
  count = var.enable_oidc_discovery_rbac ? 1 : 0

  metadata {
    name = "konflux-oidc-issuer-discovery"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:service-account-issuer-discovery"
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = "system:unauthenticated"
  }
}
