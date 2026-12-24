# Keyless SLSA Attestations (Sigstore Fulcio + Rekor + OIDC)

By default (matching upstream Konflux for offline and local Kind clusters), Tekton Chains signs SLSA Level 3 attestations with a cluster cosign keypair Secret (`signing-secrets`). On production Kubernetes or OpenShift clusters with an OIDC issuer trusted by Fulcio (public Sigstore or private Red Hat Trusted Artifact Signer / RHTAS), you can switch Tekton Chains and Conforma to **Sigstore keyless signing** so **no `signing-secrets` private key ever exists in Kubernetes etcd**.

Combined with [terraform/rgw-oidc](../terraform/rgw-oidc/README.md) (Ceph RGW STS) and [terraform/vault-gpg](../terraform/vault-gpg/README.md) (Vault Transit GPG signing), every signing and storage credential in the Stage-1 package supply chain is minted dynamically from short-lived projected Kubernetes ServiceAccount JWTs.

## How It Works

```text
tekton-chains-controller (tekton-pipelines)
  ├─► Mounts projected K8s ServiceAccount JWT (/var/run/sigstore/cosign/oidc-token, aud="sigstore")
  ├─► Requests ephemeral (~10m) X.509 signing cert from Fulcio (SAN URI = K8s ServiceAccount)
  ├─► Signs Stage-1/Stage-2 OCI artifacts + in-toto SLSA v0.2/v1 provenance attestations
  └─► Records signature + cert inclusion proof in Rekor transparency log

Conforma (verify-conforma / EnterpriseContractPolicy)
  └─► Verifies attestation signature against Rekor + Fulcio SAN identity + OIDC issuer (no static publicKey!)
```

## 1. Enable Keyless Mode in `terraform/konflux-operator`

Set `chains_signing_mode = "keyless"` in `terraform/konflux-operator/terraform.tfvars`:

```hcl
chains_signing_mode    = "keyless"
chains_fulcio_provider = "filesystem" # mounts projected ServiceAccount JWT (aud="sigstore")
chains_oidc_audience   = "sigstore"

# Public Sigstore (default — note: Rekor transparency log entries are public):
chains_fulcio_address  = "https://fulcio.sigstore.dev"
chains_rekor_url       = "https://rekor.sigstore.dev"

# Optional: private Sigstore / Red Hat Trusted Artifact Signer (RHTAS):
# chains_fulcio_address = "https://fulcio.sigstore.example.com"
# chains_fulcio_issuer  = "https://oidc.konflux.example.com"
# chains_rekor_url      = "https://rekor.sigstore.example.com"
# chains_tuf_mirror_url = "https://tuf.sigstore.example.com"
```

When `chains_signing_mode = "keyless"` is set, [prerequisites.tf](../terraform/konflux-operator/prerequisites.tf):
1. Configures `TektonConfig.spec.chain` with `signers.x509.fulcio.enabled: true`, `artifacts.oci.signer: x509`, `artifacts.pipelinerun.signer: x509`, `transparency.enabled: "true"`, and `signers.x509.identity.token.file: /var/run/sigstore/cosign/oidc-token`.
2. Mounts a 10-minute projected `serviceAccountToken` volume (`audience: sigstore`) onto `tekton-chains-controller`.
3. Skips creating the `tekton-chains-signing-secret` Job so no static `signing-secrets` keypair is created.

After `terraform apply`, read the expected Fulcio SAN identity directly from Terraform outputs:

```bash
terraform -chdir=terraform/konflux-operator output -raw chains_certificate_identity
# https://kubernetes.io/namespaces/tekton-pipelines/serviceaccounts/tekton-chains-controller
```

> **Public Sigstore vs Private Fulcio/RHTAS:** Public `fulcio.sigstore.dev` recognizes OIDC tokens from supported issuers (EKS, GKE, AKS, GitHub Actions, etc., or SPIFFE). For self-hosted Kubernetes clusters with a custom OIDC issuer, point `chains_fulcio_address`, `chains_rekor_url`, and `chains_tuf_mirror_url` at your private Fulcio/Rekor/TUF (or RHTAS) deployment where your cluster's OIDC issuer is registered.

## 2. Switch Conforma Policies to Keyless Verification

Edit [konflux/managed/keyless-slsa/patch-keyless-policy.yaml](../konflux/managed/keyless-slsa/patch-keyless-policy.yaml) with your cluster's OIDC `issuer`, `subject` (from `chains_certificate_identity`), and `rekorUrl`, then apply the overlay instead of `konflux/managed`:

```bash
kubectl apply -k konflux/managed/keyless-slsa
```

This patches both `ceph-policy` and `ceph-packages-policy` to drop `spec.publicKey` and enforce `spec.rekorUrl` + `spec.identity.{subject,issuer}`.

For the managed Stage-1 release pipeline ([push-packages-to-rgw.yaml](../konflux/managed/pipelines/push-packages-to-rgw.yaml)), pass the matching keyless params when invoking the pipeline (e.g. via `ReleasePlanAdmission` or pipeline overrides):
- `conformaCertIdentity`: `https://kubernetes.io/namespaces/tekton-pipelines/serviceaccounts/tekton-chains-controller`
- `conformaCertOidcIssuer`: `https://oidc.konflux.example.com`
- `conformaRekorHost`: `https://rekor.sigstore.dev`
- `conformaTufMirror`: `""` (or your private TUF mirror URL)

## 3. Verify Keyless SLSA Attestations Directly with `cosign`

```bash
cosign verify-attestation \
  --type slsaprovenance \
  --certificate-identity "https://kubernetes.io/namespaces/tekton-pipelines/serviceaccounts/tekton-chains-controller" \
  --certificate-oidc-issuer "https://oidc.konflux.example.com" \
  --rekor-url "https://rekor.sigstore.dev" \
  quay.io/ceph/ceph:tentacle-rocky10
```
