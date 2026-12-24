#!/usr/bin/env bash
set -euo pipefail

# Build Ceph .deb packages from a prefetched official source tarball inside a
# Konflux Stage-1 package-builder container.
#
# Output layout under /packages (exported into the final scratch OCI artifact):
#   /packages/debs/<arch>/*.deb
#   /packages/debs/all/*.deb
#   /packages/source/*.{dsc,changes,tar.*}
#   /packages/manifest.json

: "${CEPH_VERSION:?CEPH_VERSION must be set (e.g. 20.2.6)}"
: "${CEPH_REF:?CEPH_REF must be set (e.g. tentacle)}"
: "${UBUNTU_CODENAME:?UBUNTU_CODENAME must be set (e.g. jammy or noble)}"

ARCH="$(dpkg --print-architecture)"
JOBS="${BUILD_JOBS:-$(nproc)}"
INCLUDE_DEBUG_PACKAGES="${INCLUDE_DEBUG_PACKAGES:-false}"
TARBALL_NAME="ceph-${CEPH_VERSION}.tar.gz"
PREFETCH_TARBALL="/prefetch/output/deps/generic/${TARBALL_NAME}"
WORKDIR="/tmp/ceph-debbuild"
OUTDIR="/packages"

mkdir -p "${WORKDIR}" "${OUTDIR}/debs/${ARCH}" "${OUTDIR}/debs/all" "${OUTDIR}/source"

if [[ -f "${PREFETCH_TARBALL}" ]]; then
  TARBALL="${PREFETCH_TARBALL}"
elif [[ -f "/tmp/${TARBALL_NAME}" ]]; then
  TARBALL="/tmp/${TARBALL_NAME}"
else
  echo "Prefetched tarball not found at ${PREFETCH_TARBALL}; downloading for local dev build..."
  curl -fsSL "https://download.ceph.com/tarballs/${TARBALL_NAME}" -o "/tmp/${TARBALL_NAME}"
  TARBALL="/tmp/${TARBALL_NAME}"
fi

echo "==> Preparing Debian source tree for ${CEPH_VERSION} (${UBUNTU_CODENAME}/${ARCH})..."
cp "${TARBALL}" "${WORKDIR}/ceph_${CEPH_VERSION}.orig.tar.gz"
tar -xzf "${TARBALL}" -C "${WORKDIR}"
SRC_DIR="${WORKDIR}/ceph-${CEPH_VERSION}"

cd "${SRC_DIR}"
if [[ "${INCLUDE_DEBUG_PACKAGES}" != "true" ]]; then
  perl -ni -e 'print if (!(/^Package: .*-dbg$/../^$/))' debian/control
  perl -pi -e 's/--dbg-package=\S+//g' debian/rules
fi

DEB_VERSION="${CEPH_VERSION}-1${UBUNTU_CODENAME}"
CURRENT_VER="$(dpkg-parsechangelog -S Version 2>/dev/null || true)"
if [[ "${CURRENT_VER}" != "${DEB_VERSION}" ]]; then
  DEBEMAIL="ceph-maintainers@ceph.io" DEBFULLNAME="Ceph Konflux Builder" \
    dch -D "${UBUNTU_CODENAME}" --force-distribution -b -v "${DEB_VERSION}" \
      "Konflux build for ${CEPH_REF} (${UBUNTU_CODENAME})"
fi

echo "==> Installing Ceph Debian build dependencies..."
DEBIAN_FRONTEND=noninteractive mk-build-deps \
  --install \
  --remove \
  --tool "apt-get -o Debug::pkgProblemResolver=yes --no-install-recommends -y" \
  debian/control

echo "==> Building .deb packages for ${ARCH} (jobs=${JOBS})..."
DEB_BUILD_OPTIONS="parallel=${JOBS} nocheck" \
  dpkg-buildpackage -j"${JOBS}" -uc -us

echo "==> Collecting built .deb and source artifacts into ${OUTDIR}..."
find "${WORKDIR}" -maxdepth 1 -type f -name "*_${ARCH}.deb" ! -name "*-dbg_*" ! -name "ceph-test_*" \
  -exec cp -v {} "${OUTDIR}/debs/${ARCH}/" \;
find "${WORKDIR}" -maxdepth 1 -type f -name "*_all.deb" ! -name "*-dbg_*" \
  -exec cp -v {} "${OUTDIR}/debs/all/" \;
find "${WORKDIR}" -maxdepth 1 -type f \( -name "*.dsc" -o -name "*.changes" -o -name "*.debian.tar.*" \) \
  -exec cp -v {} "${OUTDIR}/source/" \;

# Generate local APT Packages index inside the OCI artifact for direct Stage-2 consumption.
(cd "${OUTDIR}/debs" && dpkg-scanpackages -m . | gzip -9c > Packages.gz)

python3 - "${CEPH_REF}" "${CEPH_VERSION}" "${UBUNTU_CODENAME}" "${ARCH}" "${OUTDIR}" <<'PY'
import json, pathlib, sys
ref, ver, codename, arch, outdir = sys.argv[1:]
root = pathlib.Path(outdir)
manifest = {
    "format": "deb",
    "ceph_ref": ref,
    "ceph_version": ver,
    "codename": codename,
    "arch": arch,
    "debs": sorted(str(p.relative_to(root)) for p in (root / "debs").rglob("*.deb")),
    "source": sorted(str(p.relative_to(root)) for p in (root / "source").iterdir() if p.is_file()),
}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {root / 'manifest.json'} ({len(manifest['debs'])} .deb packages)")
PY
