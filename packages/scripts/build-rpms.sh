#!/usr/bin/env bash
set -euo pipefail

# Build Ceph RPMs + SRPMs from a prefetched official source tarball inside a
# Konflux Stage-1 package-builder container.
#
# Output layout under /packages (exported into the final scratch OCI artifact):
#   /packages/rpms/<arch>/*.rpm
#   /packages/rpms/noarch/*.rpm
#   /packages/srpms/*.src.rpm
#   /packages/manifest.json

: "${CEPH_VERSION:?CEPH_VERSION must be set (e.g. 20.2.6)}"
: "${CEPH_REF:?CEPH_REF must be set (e.g. tentacle)}"
: "${DISTRO_TAG:?DISTRO_TAG must be set (e.g. el9 or el10)}"

ARCH="$(uname -m)"
JOBS="${BUILD_JOBS:-$(nproc)}"
RPMBUILD_OPTS="${RPMBUILD_OPTS:---without ceph_test_package --without selinux}"
TARBALL_NAME="ceph-${CEPH_VERSION}.tar.gz"
PREFETCH_TARBALL="/prefetch/output/deps/generic/${TARBALL_NAME}"
WORKDIR="/tmp/ceph-rpmbuild"
OUTDIR="/packages"

mkdir -p "${WORKDIR}/"{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS} \
         "${OUTDIR}/rpms/${ARCH}" \
         "${OUTDIR}/rpms/noarch" \
         "${OUTDIR}/srpms"

if [[ -f "${PREFETCH_TARBALL}" ]]; then
  TARBALL="${PREFETCH_TARBALL}"
elif [[ -f "/tmp/${TARBALL_NAME}" ]]; then
  TARBALL="/tmp/${TARBALL_NAME}"
else
  echo "Prefetched tarball not found at ${PREFETCH_TARBALL}; downloading for local dev build..."
  curl -fsSL "https://download.ceph.com/tarballs/${TARBALL_NAME}" -o "/tmp/${TARBALL_NAME}"
  TARBALL="/tmp/${TARBALL_NAME}"
fi

echo "==> Extracting ceph.spec from ${TARBALL}..."
tar -xzf "${TARBALL}" -C "${WORKDIR}/SPECS" --strip-components=1 "ceph-${CEPH_VERSION}/ceph.spec"

# Ceph's spec expects ceph-<ver>.tar.bz2 or ceph-<ver>.tar.gz matching Source0.
SPEC_FILE="${WORKDIR}/SPECS/ceph.spec"
if grep -qE '^Source0:.*\.tar\.bz2' "${SPEC_FILE}"; then
  echo "==> Repacking tarball to bz2 to match ceph.spec Source0..."
  gzip -dc "${TARBALL}" | bzip2 -c > "${WORKDIR}/SOURCES/ceph-${CEPH_VERSION}.tar.bz2"
else
  cp "${TARBALL}" "${WORKDIR}/SOURCES/${TARBALL_NAME}"
fi

echo "==> Installing Ceph RPM build dependencies..."
dnf builddep -y --setopt=install_weak_deps=False "${SPEC_FILE}"

echo "==> Building SRPM and binary RPMs for ${ARCH} (jobs=${JOBS})..."
# shellcheck disable=SC2086
rpmbuild \
  --define "_topdir ${WORKDIR}" \
  --define "_smp_mflags -j${JOBS}" \
  ${RPMBUILD_OPTS} \
  -ba "${SPEC_FILE}"

echo "==> Collecting built RPMs and SRPMs into ${OUTDIR}..."
find "${WORKDIR}/RPMS" -type f -name "*.${ARCH}.rpm" ! -name "*-debuginfo-*" ! -name "*-debugsource-*" \
  -exec cp -v {} "${OUTDIR}/rpms/${ARCH}/" \;
find "${WORKDIR}/RPMS" -type f -name "*.noarch.rpm" \
  -exec cp -v {} "${OUTDIR}/rpms/noarch/" \;
find "${WORKDIR}/SRPMS" -type f -name "*.src.rpm" \
  -exec cp -v {} "${OUTDIR}/srpms/" \;

# Generate local repodata inside the OCI artifact so Stage-2 builds can also
# consume it directly via COPY --from without going through RGW.
createrepo_c "${OUTDIR}/rpms/${ARCH}"
createrepo_c "${OUTDIR}/rpms/noarch"
createrepo_c "${OUTDIR}/srpms"

python3 - "${CEPH_REF}" "${CEPH_VERSION}" "${DISTRO_TAG}" "${ARCH}" "${OUTDIR}" <<'PY'
import json, pathlib, sys
ref, ver, distro, arch, outdir = sys.argv[1:]
root = pathlib.Path(outdir)
manifest = {
    "format": "rpm",
    "ceph_ref": ref,
    "ceph_version": ver,
    "distro": distro,
    "arch": arch,
    "rpms": sorted(str(p.relative_to(root)) for p in (root / "rpms").rglob("*.rpm")),
    "srpms": sorted(str(p.relative_to(root)) for p in (root / "srpms").rglob("*.src.rpm")),
}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {root / 'manifest.json'} ({len(manifest['rpms'])} binary RPMs, {len(manifest['srpms'])} SRPMs)")
PY
