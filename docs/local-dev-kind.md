# Local Development with Kind (and Standalone RGW + Keyless OIDC STS)

This guide spins up a complete local **Konflux CI** instance alongside a single-PV **[Standalone Ceph RGW](https://community.ibm.com/community/user/blogs/samarah-uriarte/2026/11/04/standalone-rgw-a-new-open-source-s3-implementation)** (`icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10:v9.9.2` — zero MONs/OSDs required) on **Kind**, exercising the exact same keyless OIDC STS `AssumeRoleWithWebIdentity` workflow and 7-day `ci/` lifecycle used in production.

All Kind example configs live in [terraform/konflux-operator/examples/kind/](../terraform/konflux-operator/examples/kind/):
- [kind-config.yaml](../terraform/konflux-operator/examples/kind/kind-config.yaml) — Kind cluster with explicit OIDC issuer (`https://kubernetes.default.svc`) and host port mappings (`9443` UI, `5001` internal registry, `8180` PaC, `7480` Standalone RGW).
- [konflux.tfvars](../terraform/konflux-operator/examples/kind/konflux.tfvars) — Lean single-replica Konflux Operator + Standalone RGW (`dev_standalone_rgw = true`, `dev_rgw_enable_sts = true`, `NodePort` `30480` → `localhost:7480`).
- [rgw-oidc.tfvars](../terraform/konflux-operator/examples/kind/rgw-oidc.tfvars) — Wires `terraform/rgw-oidc` against `http://127.0.0.1:7480` and `https://kubernetes.default.svc`.

## Prerequisites

- **Machine resources:** At least **6–8 vCPUs, 12–16 GiB RAM, and 60+ GiB free disk** (Konflux + Tekton + cert-manager + Standalone RGW idle around ~6–8 GiB RAM).
- **Tools:** `kind`, `kubectl` (`v1.31.4+`), `terraform` (`>= 1.6`), `jq`, and `podman` or `docker`.

## 1. Create the Kind Cluster

```bash
kind create cluster --name ceph-konflux \
  --config terraform/konflux-operator/examples/kind/kind-config.yaml

kubectl --context kind-ceph-konflux get nodes
```

## 2. Deploy Konflux Operator + Standalone PV-Backed RGW

```bash
terraform -chdir=terraform/konflux-operator init
terraform -chdir=terraform/konflux-operator apply \
  -var-file=examples/kind/konflux.tfvars
```

Wait for the Konflux Operator, `Konflux` CR, and Standalone RGW to become ready:

```bash
kubectl --context kind-ceph-konflux wait --for=condition=Available \
  deployment/konflux-operator-controller-manager -n konflux-operator --timeout=300s
kubectl --context kind-ceph-konflux wait --for=condition=Available \
  deployment/ceph-rgw-dev -n ceph-rgw-dev --timeout=180s
kubectl --context kind-ceph-konflux get konflux konflux -o wide

# Verify Standalone RGW responds directly on localhost:7480 via NodePort 30480:
curl -fsS http://127.0.0.1:7480/
```

The Konflux UI is exposed on `https://localhost:9443` (self-signed dev cert) and the internal OCI registry on `localhost:5001`.

## 3. Configure Keyless OIDC/STS & 7-Day CI Lifecycle on Standalone RGW

Pull the generated bootstrap admin credentials from `ceph-rgw-dev/ceph-rgw-dev-credentials` and run `terraform/rgw-oidc` against `http://127.0.0.1:7480`:

```bash
export RADOSGW_ACCESS_KEY="$(kubectl --context kind-ceph-konflux get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
export RADOSGW_SECRET_KEY="$(kubectl --context kind-ceph-konflux get secret ceph-rgw-dev-credentials -n ceph-rgw-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"

terraform -chdir=terraform/rgw-oidc init
terraform -chdir=terraform/rgw-oidc apply \
  -var-file=../konflux-operator/examples/kind/rgw-oidc.tfvars
```

This creates:
- The OIDC provider for `https://kubernetes.default.svc` (`aud = ceph-rgw-sts`)
- The `ceph-packages` bucket with public-read and **7-day `ci/` lifecycle expiration**
- Prefix-scoped `konflux-ceph-pkg-staging` (`staging/*`, `ci/*`) and `konflux-ceph-pkg-production` (`releases/*`) IAM roles

No static `ceph-rgw-s3-credentials` Secret is created in `ceph-release-tenant`.

## 4. Verify Keyless OIDC `AssumeRoleWithWebIdentity` from Inside Kind

Apply the managed ServiceAccount so `ceph-release-sa` exists, then launch a one-shot test pod mounting a projected ServiceAccount token (`audience: ceph-rgw-sts`) to verify end-to-end keyless STS against Standalone RGW:

```bash
kubectl --context kind-ceph-konflux apply -f konflux/managed/serviceaccount.yaml

kubectl --context kind-ceph-konflux -n ceph-release-tenant run rgw-oidc-smoke \
  --rm -i --restart=Never \
  --image=amazon/aws-cli:latest \
  --overrides='{
    "spec": {
      "serviceAccountName": "ceph-release-sa",
      "volumes": [{
        "name": "rgw-oidc",
        "projected": {
          "sources": [{
            "serviceAccountToken": {
              "audience": "ceph-rgw-sts",
              "expirationSeconds": 3600,
              "path": "token"
            }
          }]
        }
      }],
      "containers": [{
        "name": "rgw-oidc-smoke",
        "image": "amazon/aws-cli:latest",
        "command": ["bash", "-euo", "pipefail", "-c", "
          EP=http://ceph-rgw-dev.ceph-rgw-dev.svc.cluster.local:7480
          export AWS_DEFAULT_REGION=default AWS_EC2_METADATA_DISABLED=true
          export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
          CREDS=$(aws --endpoint-url $EP --no-sign-request sts assume-role-with-web-identity \
            --role-arn arn:aws:iam:::role/konflux-ceph-pkg-staging \
            --role-session-name kind-smoke \
            --web-identity-token file:///var/run/secrets/rgw-oidc/token \
            --query '[Credentials.AccessKeyId,Credentials.SecretAccessKey,Credentials.SessionToken]' --output text)
          read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<< \"$CREDS\"
          export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
          echo ok | aws --endpoint-url $EP s3 cp - s3://ceph-packages/staging/smoke.txt
          echo \"Uploaded to staging/ OK\"
          if echo fail | aws --endpoint-url $EP s3 cp - s3://ceph-packages/releases/denied.txt 2>/dev/null; then
            echo \"ERROR: releases/ should be denied\" >&2; exit 1
          fi
          echo \"releases/ properly denied for staging role!\"
        "],
        "volumeMounts": [{
          "name": "rgw-oidc",
          "mountPath": "/var/run/secrets/rgw-oidc",
          "readOnly": true
        }]
      }]
    }
  }'
```

And read the uploaded file back from your host without credentials:

```bash
curl -fsS http://127.0.0.1:7480/ceph-packages/staging/smoke.txt
```

## 5. Apply Ceph Konflux CRs (Optional Dev Adjustments)

When running Konflux builds on a single-node Kind cluster:

1. Point `spec.data.rgw.endpoint` in `konflux/managed/release-plan-admission-packages-rgw-{staging,production}.yaml` at `http://ceph-rgw-dev.ceph-rgw-dev.svc.cluster.local:7480` (keeping `roleArn` as-is!).
2. **Single-arch builds on a laptop:** Konflux's Multi-Platform Controller is not installed on Kind, so trim `build-platforms` in `.tekton/*.yaml` to your host architecture (e.g. `["linux/x86_64"]`).
3. **Stage-1 vs Stage-2 sizing:** Stage-2 hermetic container builds and RGW release pipelines run comfortably on a 12–16 GiB Kind node. Full Stage-1 Ceph C++ source builds (`rpmbuild`/`dpkg-buildpackage`) require 16–32 GiB RAM and 50+ GiB scratch space per arch; for fast iteration on the RGW release pipeline locally, push a small mock `FROM scratch` OCI artifact with `/packages/{rpms,debs}` instead.
4. **GitHub webhooks:** Because Kind is not publicly reachable, either trigger PipelineRuns directly with `kubectl create` / `tkn`, or forward webhooks via `smee.io` to `http://localhost:8180`.

## Teardown

```bash
kind delete cluster --name ceph-konflux
```

## Notes for Minikube & MicroShift

- **Minikube:** Works nearly identically to Kind (`minikube start --cpus=6 --memory=12288 --disk-size=80g`). Change `kubeconfig_context = "minikube"` in `konflux.tfvars`, set `konflux_oidc_issuer_url` in `rgw-oidc.tfvars` to `$(kubectl get --raw /.well-known/openid-configuration | jq -r '.issuer')` (typically `https://kubernetes.default.svc.cluster.local`), and reach Standalone RGW via `minikube service ceph-rgw-dev -n ceph-rgw-dev --url` or `kubectl port-forward`.
- **MicroShift:** Keep `install_cert_manager = true` and `install_tekton = true` (MicroShift omits OLM/OpenShift Pipelines), set `ui_ingress_class = null`, ensure the `topolvm` LVM VG has space for PVCs, and grant SCCs for Standalone RGW (`oc adm policy add-scc-to-user anyuid -z default -n ceph-rgw-dev`) and Buildah build ServiceAccounts in `ceph-tenant`.
