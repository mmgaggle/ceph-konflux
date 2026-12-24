#!/usr/bin/env bash
set -euo pipefail

# Build Ceph .deb packages from either a prefetched official release tarball
# OR a Ceph git branch (e.g. https://github.com/ceph/ceph-ci.git via ./make-dist)
# inside a Konflux Stage-1 package-builder container.
#
# Output layout under /packages (exported into the final scratch OCI artifact):
#   /packages/debs/<arch>/*.deb
#   /packages/debs/all/*.deb
#   /packages/source/*.{dsc,changes,tar.*}
#   /packages/manifest.json

: "${CEPH_REF:?CEPH_REF must be set (e.g. tentacle or wip-my-branch)}"
: "${UBUNTU_CODENAME:?UBUNTU_CODENAME must be set (e.g. jammy or noble)}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fetch-ceph-source.sh
source "${SCRIPT_DIR}/fetch-ceph-source.sh"

ARCH="$(dpkg --print-architecture)"
JOBS="${BUILD_JOBS:-$(nproc)}"
INCLUDE_DEBUG_PACKAGES="${INCLUDE_DEBUG_PACKAGES:-false}"
WORKDIR="/tmp/ceph-debbuild"
OUTDIR="/packages"

mkdir -p "${WORKDIR}" "${OUTDIR}/debs/${ARCH}" "${OUTDIR}/debs/all" "${OUTDIR}/source"

fetch_ceph_source "${WORKDIR}/src-fetch"
TARBALL="${CEPH_TARBALL}"
EFFECTIVE_VER="${CEPH_EFFECTIVE_VER}"

echo "==> Preparing Debian source tree for ${EFFECTIVE_VER} (${UBUNTU_CODENAME}/${ARCH})..."
if [[ "${TARBALL}" == *.tar.bz2 ]]; then
  cp "${TARBALL}" "${WORKDIR}/ceph_${EFFECTIVE_VER}.orig.tar.bz2"
else
  cp "${TARBALL}" "${WORKDIR}/ceph_${EFFECTIVE_VER}.orig.tar.gz"
fi
tar -xf "${TARBALL}" -C "${WORKDIR}" --no-same-owner
SRC_DIR="${WORKDIR}/ceph-${EFFECTIVE_VER}"

cd "${SRC_DIR}"
if [[ "${INCLUDE_DEBUG_PACKAGES}" != "true" ]]; then
  perl -ni -e 'print if (!(/^Package: .*-dbg$/../^$/))' debian/control
  perl -pi -e 's/--dbg-package=\S+//g' debian/rules
fi

DEB_VERSION="${EFFECTIVE_VER}-1${UBUNTU_CODENAME}"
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

python3 - "${CEPH_REF}" "${EFFECTIVE_VER}" "${UBUNTU_CODENAME}" "${ARCH}" "${OUTDIR}" \
  "${CEPH_SOURCE_MODE}" "${CEPH_GIT_URL:-}" "${CEPH_GIT_REF:-}" "${CEPH_RESOLVED_SHA:-}" <<'PY'
import json, pathlib, sys
ref, ver, codename, arch, outdir, src_mode, git_url, git_ref, git_sha = sys.argv[1:]
root = pathlib.Path(outdir)
manifest = {
    "format": "deb",
    "source_mode": src_mode,
    "ceph_ref": ref,
    "ceph_version": ver,
    "codename": codename,
    "arch": arch,
    "debs": sorted(str(p.relative_to(root)) for p in (root / "debs").rglob("*.deb")),
    "source": sorted(str(p.relative_to(root)) for p in (root / "source").iterdir() if p.is_file()),
}
if git_url:
    manifest["git"] = {"url": git_url, "ref": git_ref, "sha": git_sha}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {root / 'manifest.json'} ({len(manifest['debs'])} .deb packages)")
PY
