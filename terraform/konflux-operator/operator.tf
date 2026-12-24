# -----------------------------------------------------------------------------
# 1. Fetch & Install the Konflux Operator (konflux-ci/konflux-ci)
# -----------------------------------------------------------------------------

locals {
  konflux_manifest_url = coalesce(
    var.konflux_install_manifest_url,
    "https://github.com/konflux-ci/konflux-ci/releases/download/${var.konflux_version}/install.yaml"
  )
  use_local_konflux_manifest = (var.konflux_install_manifest_file != null ? trimspace(var.konflux_install_manifest_file) : "") != ""
}

data "http" "konflux_operator" {
  count = local.use_local_konflux_manifest ? 0 : 1
  url   = local.konflux_manifest_url
}

data "kubectl_file_documents" "konflux_operator" {
  content = local.use_local_konflux_manifest ? file(var.konflux_install_manifest_file) : data.http.konflux_operator[0].response_body
}

locals {
  konflux_operator_crds_and_ns = {
    for k, v in data.kubectl_file_documents.konflux_operator.manifests : k => v
    if contains(["CustomResourceDefinition", "Namespace"], try(yamldecode(v).kind, ""))
  }

  konflux_operator_resources = {
    for k, v in data.kubectl_file_documents.konflux_operator.manifests : k => v
    if !contains(["CustomResourceDefinition", "Namespace"], try(yamldecode(v).kind, ""))
  }

  github_auth_enabled = (
    (var.github_client_id != null ? trimspace(var.github_client_id) : "") != "" &&
    (var.github_client_secret != null ? trimspace(var.github_client_secret) : "") != ""
  )

  ui_ingress_annotations_eff = merge(
    var.ui_tls_cluster_issuer != null ? {
      "cert-manager.io/cluster-issuer" = var.ui_tls_cluster_issuer
    } : {},
    var.ui_ingress_annotations,
  )

  ui_ingress_spec = var.ui_exposure_mode == "ingress" ? merge(
    {
      enabled       = true
      fqdn          = var.ui_fqdn
      tlsSecretName = var.ui_tls_secret_name
    },
    var.ui_ingress_class != null ? { ingressClassName = var.ui_ingress_class } : {},
    length(local.ui_ingress_annotations_eff) > 0 ? { annotations = local.ui_ingress_annotations_eff } : {},
    ) : {
    nodePortService = {
      httpsPort = var.ui_node_port
    }
  }

  dex_github_connector = merge(
    {
      clientID     = "$GITHUB_CLIENT_ID"
      clientSecret = "$GITHUB_CLIENT_SECRET"
    },
    var.ui_exposure_mode == "ingress" && var.ui_fqdn != null ? {
      redirectURI = "https://${var.ui_fqdn}/idp/callback"
    } : {},
    length(var.github_allowed_orgs) > 0 ? {
      orgs = [for org in var.github_allowed_orgs : { name = org }]
    } : {},
  )

  ui_dex_spec = local.github_auth_enabled ? {
    dex = {
      env = [
        {
          name = "GITHUB_CLIENT_ID"
          valueFrom = {
            secretKeyRef = {
              name = "github-client"
              key  = "clientID"
            }
          }
        },
        {
          name = "GITHUB_CLIENT_SECRET"
          valueFrom = {
            secretKeyRef = {
              name = "github-client"
              key  = "clientSecret"
            }
          }
        },
      ]
    }
    config = {
      connectors = [
        {
          type   = "github"
          id     = "github"
          name   = "GitHub"
          config = local.dex_github_connector
        }
      ]
    }
  } : null

  konflux_cr_base_spec = merge(
    {
      ui = {
        spec = merge(
          {
            ingress = local.ui_ingress_spec
            proxy = {
              replicas = var.ui_proxy_replicas
            }
          },
          local.ui_dex_spec != null ? { dex = local.ui_dex_spec } : {},
        )
      }
      buildService = {
        spec = {
          buildControllerManager = {
            replicas = var.build_service_replicas
          }
        }
      }
      integrationService = {
        spec = {
          integrationControllerManager = {
            replicas = var.integration_service_replicas
          }
        }
      }
      releaseService = {
        spec = {
          releaseControllerManager = {
            replicas = var.release_service_replicas
          }
        }
      }
      imageController = {
        enabled = var.enable_image_controller
      }
      internalRegistry = {
        enabled = var.enable_internal_registry
      }
      defaultTenant = {
        enabled = var.enable_default_tenant
      }
      certManager = {
        createClusterIssuer = var.create_cluster_issuer
      }
      componentMetrics = {
        enabled = var.enable_component_metrics
      }
      info = {
        spec = {
          publicInfo = {
            environment = var.konflux_environment
            visibility  = var.konflux_visibility
          }
        }
      }
    },
    var.skip_default_conforma_policies ? {
      enterpriseContract = {
        skipPolicies = true
      }
    } : {},
  )

  konflux_cr_spec = merge(local.konflux_cr_base_spec, var.konflux_extra_spec)
}

# Pass 1: Install Konflux CRDs and konflux-operator Namespace first.
resource "kubectl_manifest" "konflux_operator_crds_and_ns" {
  for_each          = local.konflux_operator_crds_and_ns
  yaml_body         = each.value
  server_side_apply = true
  force_conflicts   = true
}

# Pass 2: Install Konflux Operator RBAC, Deployment, Service, Issuer, and Certificate.
resource "kubectl_manifest" "konflux_operator_resources" {
  for_each          = local.konflux_operator_resources
  yaml_body         = each.value
  server_side_apply = true
  force_conflicts   = true
  validate_schema   = false
  wait_for_rollout  = true

  depends_on = [
    kubectl_manifest.konflux_operator_crds_and_ns,
    helm_release.cert_manager,
    helm_release.trust_manager,
    kubectl_manifest.prometheus_servicemonitor_crd,
    kubectl_manifest.tekton_config,
  ]
}

# -----------------------------------------------------------------------------
# 2. Optional GitHub OAuth Secret for Konflux UI Dex Connector
# -----------------------------------------------------------------------------

resource "kubectl_manifest" "konflux_ui_namespace" {
  count             = var.deploy_konflux_cr && local.github_auth_enabled ? 1 : 0
  server_side_apply = true
  force_conflicts   = true
  field_manager     = "terraform-konflux"

  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "Namespace"
    metadata = {
      name = "konflux-ui"
    }
  })

  depends_on = [kubectl_manifest.konflux_operator_resources]
}

resource "kubernetes_secret_v1" "konflux_ui_github_client" {
  count = var.deploy_konflux_cr && local.github_auth_enabled ? 1 : 0

  metadata {
    name      = "github-client"
    namespace = "konflux-ui"
  }

  data = {
    clientID     = var.github_client_id
    clientSecret = var.github_client_secret
  }

  depends_on = [kubectl_manifest.konflux_ui_namespace]
}

# -----------------------------------------------------------------------------
# 3. Cluster-scoped Konflux Custom Resource (konflux.konflux-ci.dev/v1alpha1)
# -----------------------------------------------------------------------------

resource "kubectl_manifest" "konflux" {
  count             = var.deploy_konflux_cr ? 1 : 0
  server_side_apply = true
  force_conflicts   = true
  validate_schema   = false
  field_manager     = "terraform-konflux"

  yaml_body = yamlencode({
    apiVersion = "konflux.konflux-ci.dev/v1alpha1"
    kind       = "Konflux"
    metadata = {
      name = "konflux"
      labels = {
        "app.kubernetes.io/name"       = "konflux-operator"
        "app.kubernetes.io/managed-by" = "terraform"
      }
    }
    spec = local.konflux_cr_spec
  })

  depends_on = [
    kubectl_manifest.konflux_operator_resources,
    kubernetes_secret_v1.konflux_ui_github_client,
  ]
}
