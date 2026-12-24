# Local Builds, Lockfiles, and Validation (No Cluster Required)

You can validate every manifest, regenerate deterministic RPM/APT lockfiles, and build and smoke-test all six Stage-2 hermetic Ceph runtime containers on your workstation with just **Podman** (or Docker), **Python 3** (`pyyaml`), and **Terraform**.

## Validation Suite

```bash
make validate      # YAML syntax, Stage-1/2 Containerfile <-> lockfile parity,
                   # RPA roleArn/oidcAudience checks, bash -n on scripts, terraform fmt -check
make tf-validate   # terraform fmt -check, init -backend=false, and validate for all modules
make tf-fmt        # auto-format all *.tf files under terraform/
```

## Building & Smoke-Testing Stage-2 Ceph Containers Locally

RPM targets mount `<target>/repos/` over `/etc/yum.repos.d` to mirror Hermeto's `hermeto.repo`. Ubuntu targets prefetch SHA-256 verified `.deb` files from `artifacts.lock.yaml` and build with `--network none` to mirror Konflux/Hermeto hermetic execution exactly:

```bash
# RPM targets (CentOS Stream 9, Rocky Linux 10)
make build-squid-c9s            && make smoke-test-squid-c9s
make build-tentacle-c9s         && make smoke-test-tentacle-c9s
make build-tentacle-rocky10     && make smoke-test-tentacle-rocky10

# Ubuntu targets (22.04 Jammy, 24.04 Noble — built with --network none)
make build-squid-ubuntu2204     && make smoke-test-squid-ubuntu2204
make build-tentacle-ubuntu2204  && make smoke-test-tentacle-ubuntu2204
make build-tentacle-ubuntu2404  && make smoke-test-tentacle-ubuntu2404
```

Override container engine or host architecture if needed:

```bash
make build-tentacle-ubuntu2404 CONTAINER_ENGINE=docker LOCAL_ARCH=arm64
```

## Building the Unified RGW Release Publisher Image

Builds [Containerfile.rgw-publisher](../konflux/managed/pipelines/Containerfile.rgw-publisher) containing `skopeo`, `jq`, AWS CLI v2, `createrepo_c`, `rpm`/`rpmsign`, `dpkg-scanpackages`, `apt-ftparchive`, and `gpg`:

```bash
make build-rgw-publisher
```

## Regenerating Stage-2 Lockfiles

Regenerate lockfiles whenever you update package lists (`rpms.in.yaml` / `apt.in.yaml`), base image digests, or switch repositories to Ceph RGW (`hack/switch-to-rgw.py`):

```bash
make lockfiles       # regenerates both RPM and Ubuntu APT lockfiles
make lockfiles-rpm   # squid-c9s, tentacle-c9s, tentacle-rocky10 (via rpm-lockfile-prototype)
make lockfiles-apt   # squid-ubuntu2204, tentacle-ubuntu2204, tentacle-ubuntu2404
```

Preview switching Stage 2 to a published Ceph RGW repository without modifying files:

```bash
make switch-to-rgw-dry-run RGW_URL=https://rgw.example.com/ceph-packages/staging
```
