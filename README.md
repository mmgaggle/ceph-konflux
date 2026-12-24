# ceph-konflux

Two-stage **Konflux CI** (ADR-63) build, verification, and release configurations for upstream **Ceph Squid (v19)** and **Ceph Tentacle (v20)** across `linux/x86_64` and `linux/arm64` on **CentOS Stream 9**, **Rocky Linux 10**, **Ubuntu 22.04 (Jammy)**, and **Ubuntu 24.04 (Noble)**:

- **Stage 1 (`ceph-packages` Application):** Builds Ceph `.rpm`+`.src.rpm` and `.deb` packages from prefetched official source tarballs into lightweight `FROM scratch` **OCI package-payload artifacts** (ADR-63), verifies them, and publishes GPG-signed YUM (`repodata/`) and APT (`dists/` + `pool/`) repositories atomically to **Ceph RGW S3 object storage** via a managed Konflux release pipeline.
- **Stage 2 (`ceph` Application):** Builds 100% **hermetic** multi-arch Ceph runtime container images (consuming either upstream repos or your published Ceph RGW object-storage repos via lockfiles, or optionally nudged directly from Stage-1 OCI artifacts via `NudgeConfig`), smoke-tests them, validates Conforma SLSA L3 policies, and promotes them to Quay.

## Architecture

```text
[Stage 1: Application "ceph-packages" (6 components)]
  packages/{squid,tentacle}-src/artifacts.lock.yaml (SHA-256 verified source tarball)
    └─► .tekton/ceph-pkg-<target>-{pull-request,push}.yaml (multi-arch, 6h timeout)
          └─► Non-runnable FROM scratch OCI package artifact (/packages/{rpms,debs,manifest.json})
                ├─► Integration Test: .tekton/integration-tests/ceph-packages-verify.yaml
                ├─► Conforma Policy:  ceph-release-tenant/ceph-packages-policy (@slsa3)
                └─► Managed Release:  konflux/managed/pipelines/push-packages-to-rgw.yaml
                      └─► Extracts amd64+arm64 payloads, GPG-signs, runs createrepo_c /
                          dpkg-scanpackages + apt-ftparchive, syncs atomically to Ceph RGW S3:
                            s3://<bucket>/{staging,releases}/rpm-{squid,tentacle}/el{9,10}/
                            s3://<bucket>/{staging,releases}/debian-{squid,tentacle}/
                            s3://<bucket>/{staging,releases}/keys/release.asc

[Stage 2: Application "ceph" (6 components)]
  Consumes published Ceph RGW HTTP repos (via hack/switch-to-rgw.py + make lockfiles)
  OR upstream Storage SIG / download.ceph.com repos (default working baseline)
  (Optional: konflux/tenant/nudge-config.yaml enables direct Stage-1 OCI digest nudging)
    └─► .tekton/ceph-<target>-{pull-request,push}.yaml (multi-arch, hermetic: "true")
          ├─► Integration Test: .tekton/integration-tests/ceph-smoke-test.yaml
          ├─► Conforma Policy:  ceph-release-tenant/ceph-policy (@slsa3 + hermetic_task + source_image)
          └─► Managed Release:  push-to-external-registry -> quay.io/ceph/ceph{,-staging}
```

## Target Matrix

| Target | Stage-1 Package Component | Stage-2 Container Component | Base OS | Stage-2 Hermeto Backend | RGW Repo Path |
|---|---|---|---|---|---|
| `squid-c9s` | `ceph-pkg-squid-c9s` | `ceph-squid-c9s` | CentOS Stream 9 | `rpm` (`rpms.lock.yaml`) | `rpm-squid/el9` |
| `squid-ubuntu2204` | `ceph-pkg-squid-ubuntu2204` | `ceph-squid-ubuntu2204` | Ubuntu 22.04 | `generic` (`artifacts.lock.yaml`) | `debian-squid` (`jammy`) |
| `tentacle-c9s` | `ceph-pkg-tentacle-c9s` | `ceph-tentacle-c9s` | CentOS Stream 9 | `rpm` (`rpms.lock.yaml`) | `rpm-tentacle/el9` |
| `tentacle-rocky10` | `ceph-pkg-tentacle-rocky10` | `ceph-tentacle-rocky10` | Rocky Linux 10 | `rpm` (`rpms.lock.yaml`) | `rpm-tentacle/el10` |
| `tentacle-ubuntu2204` | `ceph-pkg-tentacle-ubuntu2204` | `ceph-tentacle-ubuntu2204` | Ubuntu 22.04 | `generic` (`artifacts.lock.yaml`) | `debian-tentacle` (`jammy`) |
| `tentacle-ubuntu2404` | `ceph-pkg-tentacle-ubuntu2404` | `ceph-tentacle-ubuntu2404` | Ubuntu 24.04 | `generic` (`artifacts.lock.yaml`) | `debian-tentacle` (`noble`) |

## Repository Layout

```text
.
├── packages/                                  # Stage-1 source-to-package builders (ADR-63)
│   ├── scripts/
│   │   ├── build-rpms.sh                      # rpmbuild + createrepo_c -> /packages
│   │   └── build-debs.sh                      # dpkg-buildpackage + Packages.gz -> /packages
│   ├── squid-src/artifacts.lock.yaml          # ceph-19.2.8.tar.gz (SHA-256 pinned)
│   ├── tentacle-src/artifacts.lock.yaml       # ceph-20.2.6.tar.gz (SHA-256 pinned)
│   └── <target>/Containerfile                 # Multi-stage builder -> FROM scratch OCI payload
├── <target>/                                  # Stage-2 hermetic runtime container contexts
│   ├── Containerfile
│   ├── keys/                                  # Official GPG public keys
│   ├── repos/ & rpms.{in,lock}.yaml           # RPM targets (c9s, rocky10)
│   └── apt.in.yaml, artifacts.lock.yaml, debs-*.list  # Ubuntu targets (22.04, 24.04)
├── .tekton/
│   ├── ceph-pkg-<target>-{pull-request,push}.yaml     # Stage-1 PaC PipelineRuns (12 files)
│   ├── ceph-<target>-{pull-request,push}.yaml         # Stage-2 PaC PipelineRuns (12 files)
│   └── integration-tests/
│       ├── ceph-packages-verify.yaml          # Stage-1 OCI package artifact verifier
│       └── ceph-smoke-test.yaml               # Stage-2 multi-arch + Ceph/Ganesha smoke test
├── konflux/
│   ├── tenant/                                # Developer tenant CRs (ceph-tenant)
│   │   ├── application{,-packages}.yaml
│   │   ├── component-{pkg-,}<target>.yaml
│   │   ├── imagerepository-{pkg-,}<target>.yaml
│   │   ├── integration-test-scenario-*.yaml
│   │   ├── release-plan-*.yaml
│   │   ├── nudge-config.yaml                  # Konflux v1beta2 NudgeConfig (Stage 1 -> Stage 2)
│   │   └── release-rolebinding.yaml
│   └── managed/                               # Managed release CRs & RGW pipeline (ceph-release-tenant)
│       ├── serviceaccount.yaml
│       ├── enterprise-contract-policy{,-packages}.yaml
│       ├── release-plan-admission-*.yaml
│       └── pipelines/
│           ├── push-packages-to-rgw.yaml      # Managed Tekton release Pipeline (Conforma + RGW)
│           ├── tasks/push-packages-to-rgw.yaml
│           └── Containerfile.rgw-publisher    # Optional unified RPM+DEB+AWSCLI publisher image
├── hack/
│   ├── update-lockfiles.sh                    # Regenerate Stage-2 RPM lockfiles
│   ├── update-apt-lockfiles.py                # Resolve Ubuntu APT closures -> artifacts.lock.yaml
│   ├── switch-to-rgw.py                       # Point Stage-2 repos at your published Ceph RGW URL
│   └── validate.py                            # Validate all Stage-1, RGW, and Stage-2 configs
├── renovate.json
└── Makefile
```

## Key Ceph RGW & Konflux Details

- **Konflux ADR-63 Compliance:** Stage-1 builds push non-runnable `FROM scratch` OCI package artifacts to Quay so Konflux Snapshots, Tekton Chains signing, SLSA L3 provenance, and Conforma verification work natively. Only the **managed release pipeline** (`konflux/managed/pipelines/push-packages-to-rgw.yaml`) holds Ceph RGW S3 write credentials and GPG signing keys.
- **Ceph RGW S3 Compatibility:** `konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml` sets `addressing_style = path`, `AWS_REQUEST_CHECKSUM_CALCULATION=when_required`, and `AWS_RESPONSE_CHECKSUM_VALIDATION=when_required` (preventing AWS CLI v2.23+ / botocore 1.36+ checksum header incompatibilities against Ceph RGW) and uploads package blobs *before* `repodata/` / `dists/` metadata so live clients never see broken indices.
- **Publisher Tooling Image:** If you publish **both** RPM and DEB packages with `push-packages-to-rgw`, build [Containerfile.rgw-publisher](konflux/managed/pipelines/Containerfile.rgw-publisher) (`make build-rgw-publisher`), push it to your registry, and point `publish-to-rgw`'s `image:` to its digest so both `createrepo_c`/`rpm` and `dpkg-scanpackages`/`apt-ftparchive` are available in the task pod.

## Customization & Onboarding

Replace placeholders before applying to your cluster:

| Placeholder | Default | Files |
|---|---|---|
| GitHub repository URL | `https://github.com/mmgaggle/ceph-konflux` | `.tekton/*.yaml`, `konflux/tenant/component-*.yaml`, `konflux/tenant/integration-test-scenario-*.yaml`, `konflux/managed/release-plan-admission-packages-rgw-*.yaml`, `konflux/managed/pipelines/push-packages-to-rgw.yaml` |
| Developer / Managed namespaces | `ceph-tenant` / `ceph-release-tenant` | `.tekton/*.yaml`, `konflux/tenant/*.yaml`, `konflux/managed/*.yaml` |
| Ceph RGW endpoint & bucket | `https://rgw.example.com`, bucket `ceph-packages` | `konflux/managed/release-plan-admission-packages-rgw-*.yaml` |
| Quay repositories | `quay.io/ceph/ceph{,-staging}` | `konflux/managed/release-plan-admission-{staging,production}.yaml` |

### 1. Create Managed Secrets in `ceph-release-tenant`

See [konflux/managed/serviceaccount.yaml](konflux/managed/serviceaccount.yaml) for exact `kubectl create secret` commands for:
- `ceph-quay-push-secret` (Stage-2 container promotion to Quay)
- `ceph-rgw-s3-credentials` (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `ca-bundle.crt`)
- `ceph-pkg-signing-key` (`gpg.key`, optional `gpg.key_id`, `gpg.passphrase`)

### 2. Apply Konflux Manifests

```bash
kubectl apply -k konflux/managed
kubectl apply -k konflux/tenant
```

### 3. Switch Stage 2 to Your Published Ceph RGW Repos

Once Stage 1 has published packages (and `keys/release.asc`) to your Ceph RGW bucket:

```bash
curl -fsSL https://rgw.example.com/ceph-packages/staging/keys/release.asc -o /tmp/rgw-release.asc
./hack/switch-to-rgw.py \
  --rgw-url https://rgw.example.com/ceph-packages/staging \
  --gpg-key /tmp/rgw-release.asc
make lockfiles
make validate
```

## Local Validation & Testing

```bash
make validate
make build-tentacle-rocky10 && make smoke-test-tentacle-rocky10
make build-squid-ubuntu2204 && make smoke-test-squid-ubuntu2204
make build-tentacle-ubuntu2204 && make smoke-test-tentacle-ubuntu2204
make build-tentacle-ubuntu2404 && make smoke-test-tentacle-ubuntu2404
```
