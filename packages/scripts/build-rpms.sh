#!/usr/bin/env bash
set -euo pipefail

# Build Ceph RPMs + SRPMs from either a prefetched official release tarball
# OR a Ceph git branch (e.g. https://github.com/ceph/ceph-ci.git via ./make-dist)
# inside a Konflux Stage-1 package-builder container.
#
# Output layout under /packages (exported into the final scratch OCI artifact):
#   /packages/rpms/<arch>/*.rpm
#   /packages/rpms/noarch/*.rpm
#   /packages/srpms/*.src.rpm
#   /packages/manifest.json

: "${CEPH_REF:?CEPH_REF must be set (e.g. tentacle or wip-my-branch)}"
: "${DISTRO_TAG:?DISTRO_TAG must be set (e.g. el9 or el10)}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fetch-ceph-source.sh
source "${SCRIPT_DIR}/fetch-ceph-source.sh"

ARCH="$(uname -m)"
JOBS="${BUILD_JOBS:-$(nproc)}"
RPMBUILD_OPTS="${RPMBUILD_OPTS:---without ceph_test_package --without selinux}"
WORKDIR="/tmp/ceph-rpmbuild"
OUTDIR="/packages"

mkdir -p "${WORKDIR}/"{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS} \
         "${OUTDIR}/rpms/${ARCH}" \
         "${OUTDIR}/rpms/noarch" \
         "${OUTDIR}/srpms"

fetch_ceph_source "${WORKDIR}/src-fetch"
TARBALL="${CEPH_TARBALL}"
EFFECTIVE_VER="${CEPH_EFFECTIVE_VER}"

echo "==> Extracting ceph.spec from ${TARBALL} (version=${EFFECTIVE_VER})..."
tar -xf "${TARBALL}" -C "${WORKDIR}/SPECS" --strip-components=1 "ceph-${EFFECTIVE_VER}/ceph.spec"

# Ceph's spec expects ceph-<ver>.tar.bz2 or ceph-<ver>.tar.gz matching Source0.
SPEC_FILE="${WORKDIR}/SPECS/ceph.spec"
if grep -qE '^Source0:.*\.tar\.bz2' "${SPEC_FILE}"; then
  if [[ "${TARBALL}" == *.tar.bz2 ]]; then
    cp "${TARBALL}" "${WORKDIR}/SOURCES/ceph-${EFFECTIVE_VER}.tar.bz2"
  else
    echo "==> Repacking tarball to bz2 to match ceph.spec Source0..."
    gzip -dc "${TARBALL}" | bzip2 -c > "${WORKDIR}/SOURCES/ceph-${EFFECTIVE_VER}.tar.bz2"
  fi
else
  if [[ "${TARBALL}" == *.tar.gz ]]; then
    cp "${TARBALL}" "${WORKDIR}/SOURCES/ceph-${EFFECTIVE_VER}.tar.gz"
  else
    echo "==> Repacking tarball to gz to match ceph.spec Source0..."
    bzip2 -dc "${TARBALL}" | gzip -c > "${WORKDIR}/SOURCES/ceph-${EFFECTIVE_VER}.tar.gz"
  fi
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

python3 - "${CEPH_REF}" "${EFFECTIVE_VER}" "${DISTRO_TAG}" "${ARCH}" "${OUTDIR}" \
  "${CEPH_SOURCE_MODE}" "${CEPH_GIT_URL:-}" "${CEPH_GIT_REF:-}" "${CEPH_RESOLVED_SHA:-}" <<'PY'
import json, pathlib, sys
ref, ver, distro, arch, outdir, src_mode, git_url, git_ref, git_sha = sys.argv[1:]
root = pathlib.Path(outdir)
manifest = {
    "format": "rpm",
    "source_mode": src_mode,
    "ceph_ref": ref,
    "ceph_version": ver,
    "distro": distro,
    "arch": arch,
    "rpms": sorted(str(p.relative_to(root)) for p in (root / "rpms").rglob("*.rpm")),
    "srpms": sorted(str(p.relative_to(root)) for p in (root / "srpms").rglob("*.src.rpm")),
}
if git_url:
    manifest["git"] = {"url": git_url, "ref": git_ref, "sha": git_sha}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {root / 'manifest.json'} ({len(manifest['rpms'])} binary RPMs, {len(manifest['srpms'])} SRPMs)")
PY
