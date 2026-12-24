# Getting Started (Cluster / Production Setup)

This guide walks through deploying Konflux CI, configuring keyless Ceph RGW OIDC/STS federation, applying the Ceph Stage-1 and Stage-2 manifests, and switching Stage-2 builds onto your published RGW repositories.

For a fast single-machine local cluster with zero external Ceph infrastructure, see [Local Development with Kind](local-dev-kind.md). For workstation-only validation and container builds without a cluster, see [Local Builds & Validation](local-builds.md).

## Prerequisites

- **Local CLI tools:** `git`, `kubectl` (`v1.31.4+`), `terraform` (`>= 1.6`), `jq`, `python3` (+ `pyyaml`), and `podman` (or `docker`)
- **Kubernetes or OpenShift cluster:** `cluster-admin` access and a default `StorageClass`
- **Ceph RGW cluster** (Squid 19.2+ or Tentacle 20.2+ with STS enabled — or enable `dev_standalone_rgw = true` in step 2 for a single-PV dev RGW)
- **Container registry:** A Quay.io (or compatible OCI) robot account with push access

## 1. Clone and Validate Locally

```bash
git clone https://github.com/mmgaggle/ceph-konflux.git
cd ceph-konflux

make validate       # validates Tekton/Konflux CRs, lockfiles, bash scripts, and Terraform fmt
make tf-validate    # validates terraform/konflux-operator and terraform/rgw-oidc
```

## 2. Deploy the Konflux Operator & Prerequisites

If your cluster does not already run Konflux, use [terraform/konflux-operator](../terraform/konflux-operator/README.md) to install `cert-manager`, `trust-manager`, Tekton Operator (Pipelines, Chains, Results, Pipelines-as-Code), the **Konflux Operator** (`v0.2.2`), the cluster-scoped `Konflux` CR, and the `ceph-tenant` / `ceph-release-tenant` namespaces:

```bash
cd terraform/konflux-operator
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars (ui_fqdn, ui_ingress_class, optional GitHub OAuth)
# On OpenShift (pre-installed cert-manager & OpenShift Pipelines), set:
#   install_cert_manager    = false
#   install_prometheus_crds = false
#   install_tekton          = false
#   tekton_target_namespace = "openshift-pipelines"
#   ui_ingress_class        = null

terraform init && terraform apply
kubectl wait --for=condition=Available deployment/konflux-operator-controller-manager \
  -n konflux-operator --timeout=300s
kubectl get konflux konflux -o wide
```

## 3. Configure Keyless Ceph RGW OIDC/STS Federation

Enable STS on your Ceph RGW daemons and grant bootstrap caps to the admin user running Terraform (never stored in Konflux):

```bash
ceph config set global rgw_s3_auth_use_sts true
ceph config set global rgw_sts_key "$(openssl rand -hex 8)"
# Restart/redeploy RGW daemons, then grant bootstrap admin caps:
radosgw-admin caps add --uid=tf-admin --caps="oidc-provider=*;roles=*;buckets=*"
```

Discover your Konflux cluster's OIDC issuer URL and apply [terraform/rgw-oidc](../terraform/rgw-oidc/README.md) (which registers the OIDC provider, creates the `ceph-packages` bucket with a **7-day lifecycle expiration** on `ci/`, and creates the prefix-scoped staging and production IAM roles):

```bash
OIDC_ISSUER="$(kubectl get --raw /.well-known/openid-configuration | jq -r '.issuer')"

cd ../rgw-oidc
cp terraform.tfvars.example terraform.tfvars
# Set rgw_endpoint and konflux_oidc_issuer_url = "$OIDC_ISSUER"

export RADOSGW_ACCESS_KEY='<tf-admin-access-key>'
export RADOSGW_SECRET_KEY='<tf-admin-secret-key>'
terraform init && terraform apply
```

*(On self-hosted Kubernetes clusters where Ceph RGW needs unauthenticated access to `/.well-known/openid-configuration` and `/openid/v1/jwks`, set `enable_oidc_discovery_rbac = true` in `terraform/konflux-operator` or apply [k8s-oidc-discovery-rbac.yaml](../terraform/rgw-oidc/k8s-oidc-discovery-rbac.yaml).)*

## 4. Configure Keyless Vault GPG Signing (Optional — Eliminates Static GPG Secrets)

To let HashiCorp Vault (or OpenBao) sign RPMs and APT `Release.gpg`/`InRelease` metadata inside its built-in `transit` engine using projected Kubernetes ServiceAccount JWTs (so private GPG keys never leave Vault and never live in Kubernetes Secrets), apply [terraform/vault-gpg](../terraform/vault-gpg/README.md) — see [Keyless Vault GPG Signing](vault-gpg-signing.md) for details:

```bash
cd ../vault-gpg
cp terraform.tfvars.example terraform.tfvars
# Set vault_address and konflux_oidc_issuer_url = "$OIDC_ISSUER"

export VAULT_TOKEN='<vault-admin-token>'
terraform init && terraform apply
```

## 5. Provision Quay Registry Secret & Apply Konflux Manifests

With both Ceph RGW OIDC STS and Vault Transit GPG signing enabled, the **only** Kubernetes Secret needed in `ceph-release-tenant` is the Quay push secret (see [serviceaccount.yaml](../konflux/managed/serviceaccount.yaml) for optional private CA ConfigMaps or legacy static-key fallbacks):

```bash
# Quay push secret for Stage-2 container releases
kubectl create secret docker-registry ceph-quay-push-secret \
  -n ceph-release-tenant \
  --docker-server=quay.io \
  --docker-username='<robot-username>' \
  --docker-password='<robot-token>'
```

Before applying, update the placeholders below (especially `spec.data.rgw.endpoint`, `spec.data.rgw.vault.address`, and your unified publisher image digest from `make build-rgw-publisher`), then apply:

```bash
cd ../..
# Standard cluster cosign keypair mode:
kubectl apply -k konflux/managed
# Or, if you enabled chains_signing_mode = "keyless" (Sigstore Fulcio + Rekor; see docs/keyless-slsa.md):
# kubectl apply -k konflux/managed/keyless-slsa

kubectl apply -k konflux/tenant
```

## 6. Switch Stage 2 to Your Published Ceph RGW Repositories

Once Stage 1 has published signed packages and `keys/release.asc` to your RGW bucket, point Stage-2 repo configs and hermetic lockfiles at your RGW URL:

```bash
curl -fsSL https://rgw.example.com/ceph-packages/staging/keys/release.asc -o /tmp/rgw-release.asc
./hack/switch-to-rgw.py \
  --rgw-url https://rgw.example.com/ceph-packages/staging \
  --gpg-key /tmp/rgw-release.asc
make lockfiles
make validate
```

## Customization Placeholders Reference

| Placeholder | Default | Files |
|---|---|---|
| GitHub repository URL | `https://github.com/mmgaggle/ceph-konflux` | `.tekton/*.yaml`, `konflux/tenant/component-*.yaml`, `konflux/tenant/integration-test-scenario-*.yaml`, `konflux/managed/release-plan-admission-packages-rgw-*.yaml`, `konflux/managed/pipelines/push-packages-to-rgw.yaml` |
| Developer / Managed namespaces | `ceph-tenant` / `ceph-release-tenant` | `.tekton/*.yaml`, `konflux/tenant/*.yaml`, `konflux/managed/*.yaml`, `terraform/*/variables.tf` |
| Ceph RGW endpoint & bucket | `https://rgw.example.com`, bucket `ceph-packages` | `konflux/managed/release-plan-admission-packages-rgw-*.yaml`, `terraform/rgw-oidc/` |
| Quay repositories | `quay.io/ceph/ceph{,-staging}` | `konflux/managed/release-plan-admission-{staging,production}.yaml` |
