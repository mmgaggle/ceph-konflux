# Keyless GPG Package Signing with HashiCorp Vault

Stage-1 Ceph RPMs (`rpmsign --addsign`) and APT repository metadata (`Release.gpg` + `InRelease`) can be signed directly by **HashiCorp Vault** (or **OpenBao**) using projected Kubernetes ServiceAccount JWTs — **eliminating static `ceph-pkg-signing-key` Kubernetes Secrets** while ensuring private key material **never leaves Vault**.

## How It Works

```text
push-packages-to-rgw pod (ceph-release-tenant/ceph-release-sa)
  ├─► Mounts projected K8s ServiceAccount JWT (/var/run/secrets/vault-jwt/token, aud="vault")
  ├─► POST /v1/auth/jwt-konflux/login  (Vault verifies JWT against Konflux OIDC JWKS — no static K8s token in Vault!)
  │     └─► Returns short-lived Vault token scoped ONLY to read key metadata + sign
  ├─► vault-gpg-sign export-pubkey     (builds deterministic self-signed RFC 4880 keys/release.asc from Vault key creation_time)
  ├─► rpmsign --addsign                (calls vault-gpg-sign sign-binary -> Vault Transit RSA-4096 PKCS#1 v1.5)
  └─► APT metadata                     (vault-gpg-sign clearsign -> InRelease, sign-detached -> Release.gpg)
```

### Key Properties
- **Zero custom Vault plugins:** Uses Vault's built-in `transit` secrets engine (`exportable = false`, `deletion_allowed = false`, compatible with Vault OSS, OpenBao, HCP Vault, and Vault Enterprise HSM/KMIP).
- **Zero static credentials on either side:** Konflux pods authenticate with short-lived projected ServiceAccount tokens (`audience: vault`); Vault verifies those tokens against the Konflux cluster's OIDC JWKS (`auth/jwt`) rather than storing a long-lived Kubernetes `TokenReview` token.
- **Deterministic public key fingerprint:** `vault-gpg-sign` uses Vault's immutable Transit key `creation_time` as the OpenPGP v4 public-key timestamp, so `keys/release.asc` has the exact same fingerprint across every release run and verifies cleanly with `rpm --import`, `rpm -K`, `dnf`, `gpg --verify`, and `gpgv`/`apt`.
- **Separate staging & production keys:** [terraform/vault-gpg](../terraform/vault-gpg/README.md) provisions isolated keys (`ceph-pkg-staging`, `ceph-pkg-production`) and separate least-privilege JWT roles (`konflux-ceph-gpg-staging`, `konflux-ceph-gpg-production`).

## 1. Provision Vault with Terraform

```bash
OIDC_ISSUER="$(kubectl get --raw /.well-known/openid-configuration | jq -r '.issuer')"

cd terraform/vault-gpg
cp terraform.tfvars.example terraform.tfvars
# Set vault_address and konflux_oidc_issuer_url = "$OIDC_ISSUER"

export VAULT_TOKEN='<vault-admin-token>'
terraform init && terraform apply
```

*(If your Konflux cluster is self-hosted and Vault needs anonymous access to `/.well-known/openid-configuration` and `/openid/v1/jwks`, set `enable_oidc_discovery_rbac = true` in `terraform/konflux-operator` or apply [k8s-oidc-discovery-rbac.yaml](../terraform/rgw-oidc/k8s-oidc-discovery-rbac.yaml).)*

## 2. Build & Point `push-packages-to-rgw` at the Publisher Image

[Containerfile.rgw-publisher](../konflux/managed/pipelines/Containerfile.rgw-publisher) bundles [vault-gpg-sign.py](../konflux/managed/pipelines/vault-gpg-sign.py) at `/usr/local/bin/vault-gpg-sign` alongside `rpm`, `rpmsign`, `createrepo_c`, `dpkg-scanpackages`, `apt-ftparchive`, `skopeo`, and AWS CLI v2:

```bash
make build-rgw-publisher
# Push to your registry and set publish-to-rgw's image: digest in
# konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml
```

## 3. Configure the Stage-1 ReleasePlanAdmissions

Both [release-plan-admission-packages-rgw-staging.yaml](../konflux/managed/release-plan-admission-packages-rgw-staging.yaml) and [release-plan-admission-packages-rgw-production.yaml](../konflux/managed/release-plan-admission-packages-rgw-production.yaml) include a `spec.data.rgw.vault` block:

```yaml
spec:
  data:
    rgw:
      gpgSign: true
      vault:
        address: https://vault.example.com
        authMount: jwt-konflux
        role: konflux-ceph-gpg-production
        jwtAudience: vault
        transitMount: transit-ceph-gpg
        keyName: ceph-pkg-production
        keyUid: "Ceph Konflux Release Signing Key <ceph-maintainers@ceph.io>"
        # Optional Vault Enterprise namespace:
        # namespace: ceph-release
```

If your Vault server uses a private TLS CA, create the optional `ceph-vault-ca-bundle` ConfigMap in `ceph-release-tenant`:

```bash
kubectl create configmap ceph-vault-ca-bundle \
  -n ceph-release-tenant \
  --from-file=ca-bundle.crt=./vault-ca.crt
```

*(To fall back to a static GPG private key Secret instead of Vault, omit the `spec.data.rgw.vault` block and provision `ceph-pkg-signing-key` as shown in [serviceaccount.yaml](../konflux/managed/serviceaccount.yaml).)*
