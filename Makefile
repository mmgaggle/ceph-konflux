CONTAINER_ENGINE ?= podman
TERRAFORM ?= terraform
IMAGE_PREFIX ?= localhost/ceph-konflux
LOCAL_ARCH ?= amd64
PREFETCH_CACHE ?= $(CURDIR)/.cache/prefetch

RPM_TARGETS := squid-c9s tentacle-c9s tentacle-rocky10
APT_TARGETS := squid-ubuntu2204 tentacle-ubuntu2204 tentacle-ubuntu2404
TF_DIRS := terraform/konflux-operator terraform/rgw-oidc terraform/vault-gpg

.PHONY: help lockfiles lockfiles-rpm lockfiles-apt validate tf-fmt tf-validate switch-to-rgw-dry-run \
        build-pkg-git \
        build-squid-c9s build-tentacle-c9s build-tentacle-rocky10 \
        build-squid-ubuntu2204 build-tentacle-ubuntu2204 build-tentacle-ubuntu2404 \
        build-rgw-publisher \
        smoke-test-squid-c9s smoke-test-tentacle-c9s smoke-test-tentacle-rocky10 \
        smoke-test-squid-ubuntu2204 smoke-test-tentacle-ubuntu2204 smoke-test-tentacle-ubuntu2404

help:
	@echo "Lockfile targets:"
	@echo "  make lockfiles                     Regenerate all Stage-2 RPM and APT lockfiles"
	@echo "  make lockfiles-rpm                 Regenerate rpms.lock.yaml ($(RPM_TARGETS))"
	@echo "  make lockfiles-apt                 Regenerate artifacts.lock.yaml ($(APT_TARGETS))"
	@echo "Validation & RGW tooling:"
	@echo "  make validate                      Validate all Stage-1, RGW release, Terraform, and Stage-2 configs"
	@echo "  make tf-fmt                        Format all Terraform files under terraform/"
	@echo "  make tf-validate                   Run terraform fmt -check, init -backend=false, and validate for all modules"
	@echo "  make build-rgw-publisher           Build local Ceph RGW release-publisher tooling image"
	@echo "  make build-pkg-git TARGET=tentacle-rocky10 CEPH_GIT_REF=wip-foo  Build Stage-1 packages from ceph-ci git branch"
	@echo "  make switch-to-rgw-dry-run RGW_URL=https://rgw.example.com/ceph-packages/staging"
	@echo "Local Stage-2 builds & smoke tests:"
	@echo "  make build-<target>                Build local Stage-2 container image"
	@echo "  make smoke-test-<target>           Run binary/config smoke checks on local image"
	@echo "  Targets: $(RPM_TARGETS) $(APT_TARGETS)"

lockfiles: lockfiles-rpm lockfiles-apt

lockfiles-rpm:
	./hack/update-lockfiles.sh $(RPM_TARGETS)

lockfiles-apt:
	./hack/update-apt-lockfiles.py resolve $(APT_TARGETS)

validate:
	python3 ./hack/validate.py

tf-fmt:
	$(TERRAFORM) -chdir=terraform fmt -recursive

tf-validate:
	$(TERRAFORM) -chdir=terraform fmt -recursive -check -diff
	@for dir in $(TF_DIRS); do \
		echo "==> Validating $$dir"; \
		$(TERRAFORM) -chdir="$$dir" init -backend=false -input=false && \
		$(TERRAFORM) -chdir="$$dir" validate || exit 1; \
	done

switch-to-rgw-dry-run:
	./hack/switch-to-rgw.py --rgw-url "$(or $(RGW_URL),https://rgw.example.com/ceph-packages/staging)" --dry-run

build-rgw-publisher:
	$(CONTAINER_ENGINE) build \
		-f konflux/managed/pipelines/Containerfile.rgw-publisher \
		-t $(IMAGE_PREFIX)-rgw-publisher:local \
		konflux/managed/pipelines

# Build Stage-1 Ceph packages directly from a ceph/ceph-ci (or custom) git branch via ./make-dist.
# Example: make build-pkg-git TARGET=tentacle-rocky10 CEPH_GIT_REF=wip-rgw-fix
TARGET ?= tentacle-rocky10
CEPH_GIT_URL ?= https://github.com/ceph/ceph-ci.git
CEPH_GIT_REF ?= tentacle
CEPH_GIT_SHA ?=
build-pkg-git:
	$(CONTAINER_ENGINE) build \
		-f packages/$(TARGET)/Containerfile \
		--build-arg CEPH_REF=$(CEPH_GIT_REF) \
		--build-arg CEPH_GIT_URL=$(CEPH_GIT_URL) \
		--build-arg CEPH_GIT_REF=$(CEPH_GIT_REF) \
		--build-arg CEPH_GIT_SHA=$(CEPH_GIT_SHA) \
		-t $(IMAGE_PREFIX)-pkg-$(TARGET):git \
		packages

# RPM local builds mount repos/ over /etc/yum.repos.d to mirror Hermeto's hermeto.repo.
build-squid-c9s:
	$(CONTAINER_ENGINE) build \
		-f squid-c9s/Containerfile \
		-v $(CURDIR)/squid-c9s/repos:/etc/yum.repos.d:ro,Z \
		--build-arg CEPH_REF=squid \
		--build-arg CEPH_RELEASE=19 \
		-t $(IMAGE_PREFIX)-squid-c9s:local \
		squid-c9s

build-tentacle-c9s:
	$(CONTAINER_ENGINE) build \
		-f tentacle-c9s/Containerfile \
		-v $(CURDIR)/tentacle-c9s/repos:/etc/yum.repos.d:ro,Z \
		--build-arg CEPH_REF=tentacle \
		--build-arg CEPH_RELEASE=20 \
		-t $(IMAGE_PREFIX)-tentacle-c9s:local \
		tentacle-c9s

build-tentacle-rocky10:
	$(CONTAINER_ENGINE) build \
		-f tentacle-rocky10/Containerfile \
		-v $(CURDIR)/tentacle-rocky10/repos:/etc/yum.repos.d:ro,Z \
		--build-arg CEPH_REF=tentacle \
		--build-arg CEPH_RELEASE=20 \
		-t $(IMAGE_PREFIX)-tentacle-rocky10:local \
		tentacle-rocky10

# Ubuntu local builds prefetch SHA-256 verified .deb files from artifacts.lock.yaml
# and build with --network none to mirror Konflux/Hermeto hermetic execution exactly.
build-squid-ubuntu2204:
	./hack/update-apt-lockfiles.py fetch --target squid-ubuntu2204 --arch $(LOCAL_ARCH) --output $(PREFETCH_CACHE)/squid-ubuntu2204
	$(CONTAINER_ENGINE) build \
		--network none \
		-f squid-ubuntu2204/Containerfile \
		-v $(PREFETCH_CACHE)/squid-ubuntu2204:/prefetch/output:ro,Z \
		--build-arg CEPH_REF=squid \
		--build-arg CEPH_RELEASE=19 \
		-t $(IMAGE_PREFIX)-squid-ubuntu2204:local \
		squid-ubuntu2204

build-tentacle-ubuntu2204:
	./hack/update-apt-lockfiles.py fetch --target tentacle-ubuntu2204 --arch $(LOCAL_ARCH) --output $(PREFETCH_CACHE)/tentacle-ubuntu2204
	$(CONTAINER_ENGINE) build \
		--network none \
		-f tentacle-ubuntu2204/Containerfile \
		-v $(PREFETCH_CACHE)/tentacle-ubuntu2204:/prefetch/output:ro,Z \
		--build-arg CEPH_REF=tentacle \
		--build-arg CEPH_RELEASE=20 \
		-t $(IMAGE_PREFIX)-tentacle-ubuntu2204:local \
		tentacle-ubuntu2204

build-tentacle-ubuntu2404:
	./hack/update-apt-lockfiles.py fetch --target tentacle-ubuntu2404 --arch $(LOCAL_ARCH) --output $(PREFETCH_CACHE)/tentacle-ubuntu2404
	$(CONTAINER_ENGINE) build \
		--network none \
		-f tentacle-ubuntu2404/Containerfile \
		-v $(PREFETCH_CACHE)/tentacle-ubuntu2404:/prefetch/output:ro,Z \
		--build-arg CEPH_REF=tentacle \
		--build-arg CEPH_RELEASE=20 \
		-t $(IMAGE_PREFIX)-tentacle-ubuntu2404:local \
		tentacle-ubuntu2404

SMOKE_CMD := ceph --version && ceph-mon --version && ceph-osd --version && \
	ceph-mgr --version && ceph-mds --version && radosgw --version && \
	ganesha.nfsd -v && ceph-volume --help >/dev/null && \
	grep -sqo "udev_sync = 0" /etc/lvm/lvm.conf && test -d /var/run/ganesha

smoke-test-squid-c9s:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-squid-c9s:local bash -euo pipefail -c '$(SMOKE_CMD)'

smoke-test-tentacle-c9s:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-tentacle-c9s:local bash -euo pipefail -c '$(SMOKE_CMD)'

smoke-test-tentacle-rocky10:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-tentacle-rocky10:local bash -euo pipefail -c '$(SMOKE_CMD)'

smoke-test-squid-ubuntu2204:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-squid-ubuntu2204:local bash -euo pipefail -c '$(SMOKE_CMD)'

smoke-test-tentacle-ubuntu2204:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-tentacle-ubuntu2204:local bash -euo pipefail -c '$(SMOKE_CMD)'

smoke-test-tentacle-ubuntu2404:
	$(CONTAINER_ENGINE) run --rm $(IMAGE_PREFIX)-tentacle-ubuntu2404:local bash -euo pipefail -c '$(SMOKE_CMD)'
