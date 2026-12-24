# Terraform Infrastructure for `ceph-konflux`

Three modular Terraform stacks that can be run independently with separate state backends and admin credentials:

| Directory | Purpose | Providers |
|---|---|---|
| [konflux-operator/](konflux-operator/README.md) | Installs cluster prerequisites (`cert-manager`, `trust-manager`, Tekton Operator + Chains + PaC), the **Konflux Operator** (`v0.2.2`), the cluster-scoped `Konflux` CR, Ceph tenant/managed namespaces, optional OIDC discovery RBAC, and an optional dev standalone PV-backed Ceph RGW (`dev_standalone_rgw = true`). | `alekc/kubectl`, `hashicorp/kubernetes`, `hashicorp/helm`, `hashicorp/http`, `hashicorp/random`, `hashicorp/time` |
| [rgw-oidc/](rgw-oidc/README.md) | Configures **Ceph RGW IAM/STS OIDC federation** with the Konflux Kubernetes cluster, provisions the package bucket (and optional dedicated CI bucket with 7-day lifecycle expiration), and creates prefix-scoped staging/production IAM roles so Konflux needs zero static RGW secrets. | `fitbeard/radosgw`, `hashicorp/tls` |
| [vault-gpg/](vault-gpg/README.md) | Configures **HashiCorp Vault / OpenBao JWT auth** against the Konflux cluster's OIDC issuer and provisions non-exportable RSA-4096 `transit` keys + least-privilege signing policies so release pods sign RPMs and APT metadata keylessly with zero static GPG Secrets. | `hashicorp/vault` |

## Recommended Order

1. Deploy the Konflux Operator and namespaces with [`terraform/konflux-operator`](konflux-operator/README.md).
2. Read the cluster's OIDC issuer URL:
   ```bash
   kubectl get --raw /.well-known/openid-configuration | jq -r '.issuer'
   ```
3. Configure Ceph RGW OIDC/STS federation with [`terraform/rgw-oidc`](rgw-oidc/README.md) using that issuer URL.
4. Configure keyless Vault Transit GPG signing with [`terraform/vault-gpg`](vault-gpg/README.md) using the same issuer URL.
5. Apply the Ceph Konflux manifests (`kubectl apply -k konflux/managed && kubectl apply -k konflux/tenant`).

## Independent State Backends

Each directory under `terraform/` is a standalone root module with its own provider configuration so cluster administrators (`konflux-operator`) and Ceph storage administrators (`rgw-oidc`) can keep separate Terraform state and credentials:

```bash
# 1) Install Konflux Operator + prerequisites + Ceph namespaces
terraform -chdir=terraform/konflux-operator init
terraform -chdir=terraform/konflux-operator apply

# 2) Configure Ceph RGW OIDC/STS federation + 7-day CI lifecycle
terraform -chdir=terraform/rgw-oidc init
terraform -chdir=terraform/rgw-oidc apply

# 3) Configure keyless Vault Transit GPG signing (optional — eliminates static GPG Secrets)
terraform -chdir=terraform/vault-gpg init
terraform -chdir=terraform/vault-gpg apply
```

Validate and format both modules together from the repo root:

```bash
make tf-validate
```
