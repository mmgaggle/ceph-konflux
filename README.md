# ceph-konflux

Two-stage **Konflux CI** (ADR-63) build, verification, and release configurations for upstream **Ceph Squid (v19)** and **Ceph Tentacle (v20)** across `linux/x86_64` and `linux/arm64`:

- **Stage 1 (`ceph-packages`):** Compiles Ceph `.rpm`+`.src.rpm` and `.deb` packages from SHA-256 pinned source tarballs (or `ceph/ceph-ci` git branches) into `FROM scratch` **OCI package-payload artifacts**, verifies them with Conforma, signs packages & repo metadata keylessly with **HashiCorp Vault Transit** (ServiceAccount JWT auth), and publishes YUM/APT repos atomically to **Ceph RGW S3** using **keyless Kubernetes OIDC STS** (zero static RGW or GPG secrets).
- **Stage 2 (`ceph`):** Builds 100% **hermetic** multi-arch Ceph runtime containers (consuming either upstream mirrors or your published Ceph RGW repos), runs smoke tests and SLSA L3 Conforma checks, and promotes images to Quay.
- **Terraform (`terraform/`):** Provisions the **Konflux Operator** (`v0.2.2`, prerequisites, optional PV-backed **Standalone RGW** for dev), **Ceph RGW OIDC/STS federation** (+ 7-day `ci/` lifecycle), and **Vault Transit GPG signing** (JWT auth).

## Documentation

| Guide | What it covers |
|---|---|
| [Getting Started (Cluster / Production)](docs/getting-started.md) | Full onboarding: Konflux Operator, keyless Ceph RGW OIDC/STS, Quay + GPG secrets, applying manifests, switching Stage 2 to RGW, placeholder reference |
| [Local Development with Kind](docs/local-dev-kind.md) | Spin up Konflux + Standalone PV-backed RGW + keyless OIDC/STS on a single machine using [examples/kind/](terraform/konflux-operator/examples/kind/), plus Minikube & MicroShift notes |
| [Building from `ceph/ceph-ci` Branches](docs/ceph-ci-branches.md) | Dual-mode git (`./make-dist`) builds, read-only Tekton Triggers webhook overlay (`konflux/tenant/ceph-ci/`), and ephemeral `ci/<branch>/<sha>/` RGW publishing with 7-day auto-expiration |
| [Keyless Vault GPG Signing](docs/vault-gpg-signing.md) | Authenticate release pods to Vault via projected ServiceAccount JWTs and sign RPMs + APT `Release.gpg`/`InRelease` inside Vault `transit` (private key never leaves Vault) |
| [Keyless SLSA Attestations](docs/keyless-slsa.md) | Switch Tekton Chains and Conforma from `signing-secrets` to Sigstore keyless Fulcio + Rekor + OIDC verification (`chains_signing_mode = "keyless"` + `konflux/managed/keyless-slsa/`) |
| [Architecture](docs/architecture.md) | Two-stage ADR-63 diagram, RPM/APT lockfile mechanics, `NudgeConfig`, OIDC STS trust model, Ceph RGW S3 compatibility details |
| [Local Builds & Validation](docs/local-builds.md) | Workstation-only workflow (no cluster needed): `make validate`, `make tf-validate`, regenerating lockfiles, and building/smoke-testing all 6 Stage-2 images |
| [Terraform Modules](terraform/README.md) | [terraform/konflux-operator](terraform/konflux-operator/README.md), [terraform/rgw-oidc](terraform/rgw-oidc/README.md), and [terraform/vault-gpg](terraform/vault-gpg/README.md) |

## Target Matrix

| Target | Stage-1 Package Component | Stage-2 Container Component | Base OS | Stage-2 Hermeto Backend | RGW Repo Path |
|---|---|---|---|---|---|
| `squid-c9s` | `ceph-pkg-squid-c9s` | `ceph-squid-c9s` | CentOS Stream 9 | `rpm` (`rpms.lock.yaml`) | `rpm-squid/el9` |
| `squid-ubuntu2204` | `ceph-pkg-squid-ubuntu2204` | `ceph-squid-ubuntu2204` | Ubuntu 22.04 | `generic` (`artifacts.lock.yaml`) | `debian-squid` (`jammy`) |
| `tentacle-c9s` | `ceph-pkg-tentacle-c9s` | `ceph-tentacle-c9s` | CentOS Stream 9 | `rpm` (`rpms.lock.yaml`) | `rpm-tentacle/el9` |
| `tentacle-rocky10` | `ceph-pkg-tentacle-rocky10` | `ceph-tentacle-rocky10` | Rocky Linux 10 | `rpm` (`rpms.lock.yaml`) | `rpm-tentacle/el10` |
| `tentacle-ubuntu2204` | `ceph-pkg-tentacle-ubuntu2204` | `ceph-tentacle-ubuntu2204` | Ubuntu 22.04 | `generic` (`artifacts.lock.yaml`) | `debian-tentacle` (`jammy`) |
| `tentacle-ubuntu2404` | `ceph-pkg-tentacle-ubuntu2404` | `ceph-tentacle-ubuntu2404` | Ubuntu 24.04 | `generic` (`artifacts.lock.yaml`) | `debian-tentacle` (`noble`) |

## Quick Start

```bash
# 1. Validate all Konflux/Tekton configs, lockfiles, and Terraform modules locally
make validate && make tf-validate

# 2. Try a hermetic Stage-2 Ceph build locally (no cluster required)
make build-tentacle-rocky10 && make smoke-test-tentacle-rocky10
make build-tentacle-ubuntu2404 && make smoke-test-tentacle-ubuntu2404
```

To deploy a full local Konflux + Standalone RGW (with keyless OIDC STS) cluster on **Kind**, follow [docs/local-dev-kind.md](docs/local-dev-kind.md). For production / OpenShift clusters, follow [docs/getting-started.md](docs/getting-started.md).

## Repository Layout

```text
.
├── docs/                  # Architecture, Getting Started, Kind local dev, and local build guides
├── packages/              # Stage-1 source-to-package builders (ADR-63 FROM scratch OCI payloads)
├── <release>-<distro>/    # Stage-2 hermetic container contexts (6 targets)
├── .tekton/               # Pipelines-as-Code PipelineRuns (24 files) & integration test pipelines
├── konflux/
│   ├── tenant/            # Developer tenant CRs (Applications, Components, ReleasePlans, NudgeConfig)
│   └── managed/           # Managed release CRs, Conforma policies, keyless OIDC RGW release pipeline
├── terraform/
│   ├── konflux-operator/  # Konflux Operator (v0.2.2) + prereqs + dev Standalone RGW + Kind example
│   ├── rgw-oidc/          # Ceph RGW IAM/STS OIDC federation + 7-day CI lifecycle
│   └── vault-gpg/         # HashiCorp Vault JWT auth + Transit RSA-4096 OpenPGP signing
├── hack/                  # Validation, lockfile regeneration, and RGW repo switching scripts
├── renovate.json
└── Makefile
```
