# Keyless SLSA (Sigstore Fulcio + Rekor) Overlay for `konflux/managed`

Switches both `EnterpriseContractPolicy` CRs (`ceph-policy` and `ceph-packages-policy`) from static cosign public-key verification (`k8s://openshift-pipelines/public-key`) to **Sigstore keyless verification** (`spec.rekorUrl` + `spec.identity.{subject,issuer}`).

See [docs/keyless-slsa.md](../../../docs/keyless-slsa.md) for the complete Tekton Chains + Conforma keyless setup.

## Usage

1. Deploy Konflux with `chains_signing_mode = "keyless"` in `terraform/konflux-operator`.
2. Update `issuer` (and `subject` / `rekorUrl` if using OpenShift or private Sigstore/RHTAS) in [patch-keyless-policy.yaml](patch-keyless-policy.yaml).
3. Apply this overlay instead of `konflux/managed` directly:
   ```bash
   kubectl apply -k konflux/managed/keyless-slsa
   ```
