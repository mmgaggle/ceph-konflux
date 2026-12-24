# Building from `ceph/ceph-ci` Git Branches

In addition to official SHA-256 pinned release tarballs (`packages/{squid,tentacle}-src/artifacts.lock.yaml`), Stage-1 package builders support building directly from any **git branch, tag, or commit SHA** pushed to `https://github.com/ceph/ceph-ci` (or any fork) — **without pushing any `.tekton/` files or commits to `ceph/ceph-ci`**.

## How Dual-Mode Source Fetching Works

[packages/scripts/fetch-ceph-source.sh](../packages/scripts/fetch-ceph-source.sh) (sourced by both [build-rpms.sh](../packages/scripts/build-rpms.sh) and [build-debs.sh](../packages/scripts/build-debs.sh)) switches behavior based on `CEPH_GIT_URL`:

| Mode | Trigger | Behavior |
|---|---|---|
| **Release tarball** (default) | `CEPH_GIT_URL` empty | Uses the Hermeto-prefetched tarball from `packages/{squid,tentacle}-src/artifacts.lock.yaml` (or downloads from `download.ceph.com/tarballs/` locally). |
| **Git branch (`ceph-ci`)** | `CEPH_GIT_URL` set | Performs a blobless clone (`--filter=blob:none`, preserving full `v*` tag history for `git describe --long`), checks out `CEPH_GIT_SHA` (or `CEPH_GIT_REF`), runs Ceph's `./make-dist` (initializing submodules, boost/liburing/pmdk, dashboard frontend, `src/.git_version`, and `ceph.spec`), derives `CEPH_VERSION` dynamically from the produced `ceph-<ver>.tar.bz2`, and builds RPMs/DEBs into the exact same `/packages/` ADR-63 OCI artifact. |

Both RPM and DEB builds record `source_mode: "git"` plus `git.{url,ref,sha}` inside `/packages/manifest.json`.

## Option 1: Trigger a Local Stage-1 Build from a `ceph/ceph-ci` Branch

```bash
make build-pkg-git \
  TARGET=tentacle-rocky10 \
  CEPH_GIT_URL=https://github.com/ceph/ceph-ci.git \
  CEPH_GIT_REF=wip-my-feature \
  CEPH_GIT_SHA=0123456789abcdef0123456789abcdef01234567
```

*(Note: compiling Ceph from source requires substantial CPU, RAM, and disk; pass `BUILD_JOBS=8` via `--build-arg` if you need to cap parallelism.)*

## Option 2: Read-Only Webhook Trigger from `ceph/ceph-ci` (Tekton Triggers)

The opt-in Kustomize overlay under [konflux/tenant/ceph-ci/](../konflux/tenant/ceph-ci/README.md) deploys a Tekton Triggers `EventListener` in `ceph-tenant` that accepts GitHub `push` webhooks from `ceph/ceph-ci` and launches Stage-1 Konflux `PipelineRun`s with `CEPH_GIT_URL`, `CEPH_GIT_REF`, and `CEPH_GIT_SHA` — keeping `ceph/ceph-ci` completely untouched.

### 1. Deploy the Webhook Overlay

```bash
# Create an HMAC secret matching the GitHub webhook configuration
kubectl create secret generic ceph-ci-webhook-secret \
  -n ceph-tenant \
  --from-literal=secretToken="$(openssl rand -hex 20)"

kubectl apply -k konflux/tenant/ceph-ci
```

### 2. Configure the GitHub Webhook (or Test Locally)

- **GitHub (`ceph/ceph-ci` Settings → Webhooks):** Point a `push`-event webhook at the exposed `el-ceph-ci-webhook` Ingress/Route URL (`application/json`) using the secret created above.
- **Filter behavior ([event-listener.yaml](../konflux/tenant/ceph-ci/event-listener.yaml)):** Ignores branch deletions and triggers on `refs/heads/wip-*`, `refs/heads/tentacle`, `refs/heads/squid`, and `refs/heads/main`. Duplicate the trigger entry in `event-listener.yaml` with additional `ceph_target` values (`tentacle-ubuntu2404`, `tentacle-c9s`, etc.) to fan out across all targets.
- **Local testing without configuring GitHub:** Port-forward `svc/el-ceph-ci-webhook` (`8080:8080`) and send an HMAC-signed `X-Hub-Signature-256` + `X-GitHub-Event: push` payload with `curl`.

## Publishing Ephemeral `ceph-ci` Packages to Ceph RGW (`ci/` + 7-Day Auto-Expiration)

Two dedicated Konflux CRs publish ephemeral `ceph-ci` branch snapshots to `s3://ceph-packages/ci/<branch>/<short-sha>/...` using the **same keyless `konflux-ceph-pkg-staging` OIDC role** (no static RGW secrets):

- [konflux/tenant/release-plan-packages-rgw-ci.yaml](../konflux/tenant/release-plan-packages-rgw-ci.yaml) (`auto-release: "false"` so regular `main` Snapshots only auto-release to `staging/`).
- [konflux/managed/release-plan-admission-packages-rgw-ci.yaml](../konflux/managed/release-plan-admission-packages-rgw-ci.yaml) (`prefix: ci`, `gpgSign: false`).

Create a `Release` CR with `spec.data.rgw.subPrefix` to isolate each branch and commit under `ci/`:

```yaml
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: ceph-ci-wip-rgw-fix-a1b2c3d4
  namespace: ceph-tenant
spec:
  snapshot: <snapshot-name>
  releasePlan: ceph-packages-rgw-ci
  data:
    rgw:
      subPrefix: wip-rgw-fix/a1b2c3d4
```

`push-packages-to-rgw` validates `subPrefix` against path traversal (`..` and non-alphanumeric characters are rejected), publishes repositories to `s3://ceph-packages/ci/wip-rgw-fix/a1b2c3d4/<repoPath>`, and the **7-day lifecycle rule** provisioned by [terraform/rgw-oidc](../terraform/rgw-oidc/README.md) automatically expires all objects under `ci/` after 7 days.
