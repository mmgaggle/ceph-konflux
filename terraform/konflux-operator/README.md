# Terraform: Konflux Operator Deployment

Installs the upstream **[Konflux Operator](https://github.com/konflux-ci/konflux-ci)** (`v0.2.2`), its Kubernetes cluster prerequisites, the cluster-scoped `Konflux` Custom Resource (`konflux.konflux-ci.dev/v1alpha1`), and the `ceph-tenant` / `ceph-release-tenant` bootstrap namespaces.

## What This Module Deploys

1. **Prerequisites (`prerequisites.tf`, each individually toggleable):**
   - `cert-manager` (`v1.21.4`) and `trust-manager` (`v0.24.0`) via Jetstack Helm charts (`install_cert_manager`, `install_trust_manager`).
   - Prometheus Operator `ServiceMonitor` CRD (`install_prometheus_crds`, needed when `enable_component_metrics = true`).
   - Upstream Tekton Operator (`v0.81.1`) + `TektonConfig` enabling Pipelines, Triggers, Chains (`in-toto` + OCI storage + deep inspection), Results, and Pipelines-as-Code (`install_tekton`).
   - Tekton Chains signing mode (`chains_signing_mode`): `"secret"` (default — bootstraps `signing-secrets` + `openshift-pipelines/public-key` for offline/Kind clusters) or `"keyless"` (Sigstore Fulcio + Rekor + projected Kubernetes ServiceAccount JWT with zero `signing-secrets` in etcd — see [docs/keyless-slsa.md](../../docs/keyless-slsa.md)).
2. **Konflux Operator & `Konflux` CR (`operator.tf`):**
   - Fetches `konflux-ci/konflux-ci` `install.yaml` (or reads a local file via `konflux_install_manifest_file` for air-gapped installs), applies CRDs & `konflux-operator` Namespace first, then RBAC/Deployment/Issuer/Certificate with Server-Side Apply and rollout wait.
   - Optionally creates the `github-client` OAuth Secret in `konflux-ui` and configures Dex GitHub login.
   - Reconciles the cluster-scoped `Konflux` CR (`metadata.name = "konflux"`) controlling UI (Ingress or NodePort), Build Service, Integration Service, Release Service, Enterprise Contract (Conforma), Image Controller, Internal Registry, and Component Metrics.
3. **Ceph-Konflux Bootstrap (`ceph_bootstrap.tf`):**
   - Creates `ceph-tenant` and `ceph-release-tenant` Namespaces labeled `konflux-ci.dev/type: tenant`, plus `konflux-integration-runner` ServiceAccount/RBAC and optional maintainer group bindings.
   - Optionally creates `ceph-rgw-ca-bundle` ConfigMap (`rgw_ca_certificate_file`) in `ceph-release-tenant` and the `system:service-account-issuer-discovery` ClusterRoleBinding (`enable_oidc_discovery_rbac = true`) for keyless Ceph RGW OIDC/STS federation.
4. **Optional Dev Standalone Ceph RGW on a PV (`dev_rgw.tf`, `dev_standalone_rgw = true`):**
   - Deploys a single-replica (`strategy: Recreate`) **[Standalone RGW](https://community.ibm.com/community/user/blogs/samarah-uriarte/2026/11/04/standalone-rgw-a-new-open-source-s3-implementation)** Deployment using the public multi-arch image `icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10:v9.9.2` (`amd64`/`arm64`/`ppc64le`/`s390x`, zero registry login needed) backed by a single `ReadWriteOnce` PersistentVolumeClaim (`subPath` mounts for POSIX objects, LMDB caches, and `/var/lib/ceph/radosgw` SQLite metadata — zero MONs, OSDs, or Rook required).
   - **Keyless OIDC STS mode (`dev_rgw_enable_sts = true`, default):** Enables `rgw_s3_auth_use_sts = true` + a generated 16-hex `rgw_sts_key` and grants `zippy` `oidc-provider=*;roles=*;buckets=*;users=*` caps so you can run [terraform/rgw-oidc](../rgw-oidc/README.md) directly against Standalone RGW and test the exact keyless production STS `AssumeRoleWithWebIdentity` workflow with zero static RGW Secrets in `ceph-release-tenant`.
   - **Static-key shortcut (`dev_rgw_enable_sts = false`):** Uses the stock container entrypoint, runs an idempotent Job to create `ceph-packages` with anonymous public-read and **7-day `ci/` lifecycle expiration**, and auto-provisions the `ceph-rgw-s3-credentials` fallback Secret in `ceph-release-tenant`.

## Usage

### Standard Kubernetes Cluster

```bash
cd terraform/konflux-operator
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars (ui_fqdn, ingress class, optional GitHub OAuth)
# export TF_VAR_github_client_secret="<oauth-client-secret>"

terraform init
terraform plan
terraform apply
```

### OpenShift Cluster (Pre-installed cert-manager & OpenShift Pipelines)

Set the prerequisite flags to `false` so Terraform reuses the platform operators and only installs the Konflux Operator, `Konflux` CR, and Ceph namespaces:

```hcl
install_cert_manager         = false
install_trust_manager        = true   # set false if already installed
install_prometheus_crds      = false  # OpenShift monitoring provides ServiceMonitor CRD
install_tekton               = false  # OpenShift Pipelines operator manages TektonConfig
tekton_target_namespace      = "openshift-pipelines"
ui_ingress_class             = null
```

### Dev / Local Mode with Standalone PV-Backed Ceph RGW (Keyless OIDC STS Included!)

For a complete turnkey **Kind** walkthrough using the ready-made configs in [examples/kind/](examples/kind/), see [docs/local-dev-kind.md](../../docs/local-dev-kind.md).

To test the entire Stage-1 → keyless OIDC STS → Ceph RGW → Stage-2 pipeline without a full Ceph cluster, enable `dev_standalone_rgw = true`:

```hcl
dev_standalone_rgw         = true
dev_rgw_enable_sts         = true   # enables OIDC + STS AssumeRoleWithWebIdentity
dev_rgw_storage_size       = "20Gi"
enable_oidc_discovery_rbac = true   # if using self-hosted K8s OIDC discovery
# Optional: expose outside the cluster for terraform/rgw-oidc and DNF/APT/Hermeto
dev_rgw_ingress_fqdn       = "rgw-dev.example.com"
```

Then point [terraform/rgw-oidc](../rgw-oidc/README.md) at the Standalone RGW endpoint using the generated bootstrap admin secret (`ceph-rgw-dev/ceph-rgw-dev-credentials`):

```bash
export RADOSGW_ACCESS_KEY="$(kubectl get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
export RADOSGW_SECRET_KEY="$(kubectl get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"
cd ../rgw-oidc && terraform init && terraform apply
```

*(If you want to skip `terraform/rgw-oidc` in dev, set `dev_rgw_enable_sts = false` instead to auto-create the bucket with 7-day `ci/` lifecycle and the static `ceph-rgw-s3-credentials` fallback Secret in `ceph-release-tenant`.)*

### Verify Operator & `Konflux` Readiness

```bash
kubectl wait --for=condition=Available deployment/konflux-operator-controller-manager \
  -n konflux-operator --timeout=300s
kubectl get konflux konflux -o wide
```

### Next Steps

1. Run [terraform/rgw-oidc](../rgw-oidc/README.md) to register this cluster's OIDC issuer in Ceph RGW and create the keyless staging/production publisher IAM roles (with 7-day CI lifecycle expiration).
2. Apply the Ceph Konflux CRs:
   ```bash
   kubectl apply -k konflux/managed
   kubectl apply -k konflux/tenant
   ```
