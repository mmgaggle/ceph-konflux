# -----------------------------------------------------------------------------
# 1. cert-manager & trust-manager (Jetstack official Helm charts)
# -----------------------------------------------------------------------------

resource "helm_release" "cert_manager" {
  count            = var.install_cert_manager ? 1 : 0
  name             = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = true
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  wait             = true
  timeout          = 600

  values = [
    yamlencode({
      crds = {
        enabled = true
      }
    })
  ]
}

resource "helm_release" "trust_manager" {
  count            = var.install_trust_manager ? 1 : 0
  name             = "trust-manager"
  namespace        = "cert-manager"
  create_namespace = true
  repository       = "https://charts.jetstack.io"
  chart            = "trust-manager"
  version          = var.trust_manager_version
  wait             = true
  timeout          = 600

  values = [
    yamlencode({
      app = {
        trust = {
          namespace = "cert-manager"
        }
      }
      secretTargets = {
        enabled = true
      }
      defaultPackage = {
        enabled = true
      }
    })
  ]

  depends_on = [helm_release.cert_manager]
}

# -----------------------------------------------------------------------------
# 2. Prometheus Operator ServiceMonitor CRD (required when componentMetrics=true)
# -----------------------------------------------------------------------------

data "http" "prometheus_servicemonitor_crd" {
  count = var.install_prometheus_crds ? 1 : 0
  url   = "https://raw.githubusercontent.com/konflux-ci/konflux-ci/${var.konflux_version}/dependencies/prometheus-operator-crds/servicemonitors.monitoring.coreos.com.yaml"
}

resource "kubectl_manifest" "prometheus_servicemonitor_crd" {
  count             = var.install_prometheus_crds ? 1 : 0
  yaml_body         = data.http.prometheus_servicemonitor_crd[0].response_body
  server_side_apply = true
  force_conflicts   = true
}

# -----------------------------------------------------------------------------
# 3. Upstream Tekton Operator + TektonConfig (Pipelines, Chains, Results, PaC)
# -----------------------------------------------------------------------------

data "http" "tekton_operator" {
  count = var.install_tekton ? 1 : 0
  url   = "https://infra.tekton.dev/tekton-releases/operator/previous/${var.tekton_operator_version}/release.yaml"
}

data "kubectl_file_documents" "tekton_operator" {
  count   = var.install_tekton ? 1 : 0
  content = data.http.tekton_operator[0].response_body
}

locals {
  tekton_operator_manifests = var.install_tekton ? data.kubectl_file_documents.tekton_operator[0].manifests : {}

  tekton_operator_crds_and_ns = {
    for k, v in local.tekton_operator_manifests : k => v
    if contains(["CustomResourceDefinition", "Namespace"], try(yamldecode(v).kind, ""))
  }

  tekton_operator_resources = {
    for k, v in local.tekton_operator_manifests : k => v
    if !contains(["CustomResourceDefinition", "Namespace"], try(yamldecode(v).kind, ""))
  }

  pac_console_url = var.ui_exposure_mode == "ingress" ? "https://${var.ui_fqdn}" : "https://localhost:${var.ui_node_port}"

  chains_keyless             = var.chains_signing_mode == "keyless"
  chains_fulcio_issuer_clean = var.chains_fulcio_issuer != null ? trimspace(var.chains_fulcio_issuer) : ""
  chains_tuf_mirror_clean    = var.chains_tuf_mirror_url != null ? trimspace(var.chains_tuf_mirror_url) : ""
  chains_mount_sa_token      = local.chains_keyless && var.chains_fulcio_provider == "filesystem"

  tekton_chain_base = {
    "artifacts.oci.storage"                        = "oci"
    "artifacts.pipelinerun.enable-deep-inspection" = "true"
    "artifacts.pipelinerun.format"                 = "in-toto"
    "artifacts.pipelinerun.storage"                = "oci"
    "artifacts.taskrun.format"                     = "in-toto"
    "artifacts.taskrun.storage"                    = ""
  }

  tekton_chain_signing = merge(
    local.chains_keyless ? {
      "artifacts.oci.signer"         = "x509"
      "artifacts.pipelinerun.signer" = "x509"
      "signers.x509.fulcio.enabled"  = true
      "signers.x509.fulcio.address"  = var.chains_fulcio_address
      "signers.x509.fulcio.provider" = var.chains_fulcio_provider
      "transparency.enabled"         = "true"
      "transparency.url"             = var.chains_rekor_url
    } : {},
    local.chains_keyless && local.chains_fulcio_issuer_clean != "" ? {
      "signers.x509.fulcio.issuer" = local.chains_fulcio_issuer_clean
    } : {},
    local.chains_mount_sa_token ? {
      "signers.x509.identity.token.file" = "/var/run/sigstore/cosign/oidc-token"
    } : {},
    local.chains_keyless && local.chains_tuf_mirror_clean != "" ? {
      "signers.x509.tuf.mirror.url" = local.chains_tuf_mirror_clean
    } : {},
    !local.chains_keyless ? {
      "transparency.enabled" = "false"
    } : {},
  )

  tekton_chain_options = merge(
    {
      disabled = false
    },
    local.chains_mount_sa_token ? {
      deployments = {
        "tekton-chains-controller" = {
          spec = {
            template = {
              spec = {
                volumes = [
                  {
                    name = "oidc-info"
                    projected = {
                      sources = [
                        {
                          serviceAccountToken = {
                            audience          = var.chains_oidc_audience
                            expirationSeconds = 600
                            path              = "oidc-token"
                          }
                        }
                      ]
                    }
                  }
                ]
                containers = [
                  {
                    name = "tekton-chains-controller"
                    volumeMounts = [
                      {
                        name      = "oidc-info"
                        mountPath = "/var/run/sigstore/cosign"
                        readOnly  = true
                      }
                    ]
                  }
                ]
              }
            }
          }
        }
      }
    } : {},
  )
}

resource "kubectl_manifest" "tekton_operator_crds_and_ns" {
  for_each          = local.tekton_operator_crds_and_ns
  yaml_body         = each.value
  server_side_apply = true
  force_conflicts   = true
}

resource "kubectl_manifest" "tekton_operator_resources" {
  for_each          = local.tekton_operator_resources
  yaml_body         = each.value
  server_side_apply = true
  force_conflicts   = true
  wait_for_rollout  = true

  depends_on = [kubectl_manifest.tekton_operator_crds_and_ns]
}

# Brief wait for Tekton Operator admission webhook & initial TektonConfig bootstrap.
resource "time_sleep" "wait_for_tekton_operator" {
  count           = var.install_tekton ? 1 : 0
  create_duration = "20s"

  depends_on = [kubectl_manifest.tekton_operator_resources]
}

resource "kubectl_manifest" "tekton_config" {
  count             = var.install_tekton ? 1 : 0
  server_side_apply = true
  force_conflicts   = true
  validate_schema   = false
  field_manager     = "terraform-konflux"

  yaml_body = yamlencode({
    apiVersion = "operator.tekton.dev/v1alpha1"
    kind       = "TektonConfig"
    metadata = {
      name = "config"
    }
    spec = {
      profile         = "basic"
      targetNamespace = var.tekton_target_namespace
      platforms = {
        kubernetes = {
          pipelinesAsCode = {
            enable = true
            settings = {
              "application-name"              = var.pac_application_name
              "custom-console-name"           = var.pac_application_name
              "custom-console-url"            = local.pac_console_url
              "custom-console-url-namespace"  = "${local.pac_console_url}/ns/{{ namespace }}"
              "custom-console-url-pr-details" = "${local.pac_console_url}/ns/{{ namespace }}/pipelinerun/{{ pr }}"
              "custom-console-url-pr-tasklog" = "${local.pac_console_url}/ns/{{ namespace }}/pipelinerun/{{ pr }}/logs/{{ task }}"
            }
          }
        }
      }
      pruner = {
        resources = ["pipelinerun", "taskrun"]
        keep      = 100
        schedule  = "0 8 * * *"
      }
      chain = merge(
        local.tekton_chain_base,
        local.tekton_chain_signing,
        {
          options = local.tekton_chain_options
        },
      )
      result = {
        disabled = false
      }
      pipeline = {
        "default-service-account" = "default"
        options = {
          disabled = false
          configMaps = {
            "config-defaults" = {
              data = {
                "default-imagepullbackoff-timeout" = "15m"
              }
            }
            "bundleresolver-config" = {
              data = {
                "fetch-timeout"    = "2m"
                "backoff-duration" = "15s"
                "backoff-factor"   = "2.0"
                "backoff-steps"    = "10"
                "backoff-cap"      = "15m"
              }
            }
            "git-resolver-config" = {
              data = {
                "fetch-timeout" = "2m"
              }
            }
          }
        }
      }
    }
  })

  depends_on = [time_sleep.wait_for_tekton_operator]
}

# -----------------------------------------------------------------------------
# 4. Tekton Chains Signing Keypair Bootstrap + Conforma Public-Key Mirror
#    Mirrors konflux-ci/dependencies/tekton-chains-rbac so k8s://openshift-pipelines/public-key
#    works identically on both vanilla Kubernetes and OpenShift.
# -----------------------------------------------------------------------------

locals {
  bootstrap_chains       = var.install_tekton && var.configure_tekton_chains_rbac && var.chains_signing_mode == "secret"
  chains_extra_namespace = var.tekton_target_namespace == "openshift-pipelines" ? "" : "openshift-pipelines"
}

resource "time_sleep" "wait_for_tekton_namespace" {
  count           = local.bootstrap_chains ? 1 : 0
  create_duration = "20s"

  depends_on = [kubectl_manifest.tekton_config]
}

resource "kubectl_manifest" "openshift_pipelines_compat_ns" {
  count             = local.bootstrap_chains && local.chains_extra_namespace != "" ? 1 : 0
  server_side_apply = true
  force_conflicts   = true

  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "Namespace"
    metadata = {
      name = local.chains_extra_namespace
    }
  })
}

resource "kubernetes_cluster_role_v1" "tekton_chains_public_key_viewer" {
  count = local.bootstrap_chains ? 1 : 0

  metadata {
    name = "tekton-chains-public-key-viewer"
  }

  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = ["public-key"]
    verbs          = ["get", "list", "watch"]
  }
}

resource "kubernetes_service_account_v1" "chains_secrets_admin" {
  count = local.bootstrap_chains ? 1 : 0

  metadata {
    name      = "chains-secrets-admin"
    namespace = var.tekton_target_namespace
  }

  depends_on = [time_sleep.wait_for_tekton_namespace]
}

resource "kubernetes_role_v1" "chains_secret_admin" {
  count = local.bootstrap_chains ? 1 : 0

  metadata {
    name      = "chains-secret-admin"
    namespace = var.tekton_target_namespace
  }

  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["list", "create", "get", "update", "patch", "delete"]
  }

  depends_on = [time_sleep.wait_for_tekton_namespace]
}

resource "kubernetes_role_binding_v1" "chains_secret_admin" {
  count = local.bootstrap_chains ? 1 : 0

  metadata {
    name      = "chains-secret-admin"
    namespace = var.tekton_target_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.chains_secret_admin[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.chains_secrets_admin[0].metadata[0].name
    namespace = var.tekton_target_namespace
  }
}

resource "kubernetes_role_binding_v1" "tekton_chains_public_key_viewer" {
  count = local.bootstrap_chains ? 1 : 0

  metadata {
    name      = "tekton-chains-public-key-viewer"
    namespace = var.tekton_target_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.tekton_chains_public_key_viewer[0].metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = "system:authenticated"
  }

  depends_on = [time_sleep.wait_for_tekton_namespace]
}

resource "kubernetes_role_v1" "chains_secret_admin_compat" {
  count = local.bootstrap_chains && local.chains_extra_namespace != "" ? 1 : 0

  metadata {
    name      = "chains-secret-admin"
    namespace = local.chains_extra_namespace
  }

  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["list", "create", "get", "update", "patch", "delete"]
  }

  depends_on = [kubectl_manifest.openshift_pipelines_compat_ns]
}

resource "kubernetes_role_binding_v1" "chains_secret_admin_compat" {
  count = local.bootstrap_chains && local.chains_extra_namespace != "" ? 1 : 0

  metadata {
    name      = "chains-secret-admin"
    namespace = local.chains_extra_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.chains_secret_admin_compat[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.chains_secrets_admin[0].metadata[0].name
    namespace = var.tekton_target_namespace
  }
}

resource "kubernetes_role_binding_v1" "tekton_chains_public_key_viewer_compat" {
  count = local.bootstrap_chains && local.chains_extra_namespace != "" ? 1 : 0

  metadata {
    name      = "tekton-chains-public-key-viewer"
    namespace = local.chains_extra_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.tekton_chains_public_key_viewer[0].metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = "system:authenticated"
  }

  depends_on = [kubectl_manifest.openshift_pipelines_compat_ns]
}

resource "kubectl_manifest" "tekton_chains_signing_secret_job" {
  count      = local.bootstrap_chains ? 1 : 0
  apply_only = true

  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata = {
      name      = "tekton-chains-signing-secret"
      namespace = var.tekton_target_namespace
    }
    spec = {
      ttlSecondsAfterFinished = 7200
      template = {
        spec = {
          serviceAccountName = "chains-secrets-admin"
          restartPolicy      = "OnFailure"
          volumes = [
            {
              name     = "tmp"
              emptyDir = {}
            }
          ]
          containers = [
            {
              name  = "chains-secret-generation"
              image = "quay.io/konflux-ci/task-runner@sha256:9f4151ff21f4c14b9151582c91a5542140bbbb6dca7861cd42081006840bec05"
              command = [
                "/bin/bash",
                "-c",
                <<-EOT
                  set -euo pipefail
                  namespace="$TARGET_NAMESPACE"
                  secret="signing-secrets"
                  cd /tmp

                  if [ "$(kubectl get secret "$secret" -n "$namespace" -o jsonpath='{.data}' --ignore-not-found --allow-missing-template-keys)" != "" ]; then
                    echo "Signing secret exists and is non-empty."
                  else
                    kubectl delete secrets "$secret" -n "$namespace" --ignore-not-found=true
                    RANDOM_PASS=$(openssl rand -base64 30)
                    env COSIGN_PASSWORD="$RANDOM_PASS" cosign generate-key-pair "k8s://$namespace/$secret"
                  fi

                  kubectl create secret generic public-key \
                    --namespace "$namespace" \
                    --from-literal=cosign.pub="$(cosign public-key --key "k8s://$namespace/$secret")" \
                    --dry-run=client -o yaml | kubectl apply -f -

                  if [ -n "$EXTRA_NAMESPACE" ]; then
                    kubectl create secret generic public-key \
                      --namespace "$EXTRA_NAMESPACE" \
                      --from-literal=cosign.pub="$(cosign public-key --key "k8s://$namespace/$secret")" \
                      --dry-run=client -o yaml | kubectl apply -f -
                  fi
                EOT
              ]
              env = [
                {
                  name  = "TARGET_NAMESPACE"
                  value = var.tekton_target_namespace
                },
                {
                  name  = "EXTRA_NAMESPACE"
                  value = local.chains_extra_namespace
                },
                {
                  name  = "HOME"
                  value = "/tmp"
                }
              ]
              resources = {
                requests = {
                  cpu    = "10m"
                  memory = "10Mi"
                }
                limits = {
                  cpu    = "100m"
                  memory = "250Mi"
                }
              }
              securityContext = {
                readOnlyRootFilesystem = true
                runAsNonRoot           = true
                runAsUser              = 1001
                runAsGroup             = 1001
              }
              volumeMounts = [
                {
                  name      = "tmp"
                  mountPath = "/tmp"
                }
              ]
            }
          ]
        }
      }
    }
  })

  depends_on = [
    kubernetes_role_binding_v1.chains_secret_admin,
    kubernetes_role_binding_v1.chains_secret_admin_compat,
    kubernetes_role_binding_v1.tekton_chains_public_key_viewer,
    kubernetes_role_binding_v1.tekton_chains_public_key_viewer_compat,
  ]
}
