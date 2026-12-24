#!/usr/bin/env bash
set -euo pipefail

# Resolve Ceph source into a ready-to-build distribution tarball for Stage-1
# RPM and DEB builders. Supports two modes:
#
#   1. Release tarball mode (default, CEPH_GIT_URL unset/empty):
#      Uses the Hermeto-prefetched tarball under /prefetch/output/deps/generic/
#      (or downloads from download.ceph.com/tarballs/ during local dev builds).
#
#   2. Git branch mode (CEPH_GIT_URL set, e.g. https://github.com/ceph/ceph-ci.git):
#      Clones CEPH_GIT_URL (with full tag graph for `git describe --long`),
#      checks out CEPH_GIT_SHA (preferred) or CEPH_GIT_REF, initializes
#      submodules, and runs Ceph's `./make-dist` to produce ceph-<ver>.tar.bz2
#      with generated ceph.spec, src/.git_version, dashboard dist, and bundled
#      dependencies (boost, liburing, pmdk).
#
# Usage (sourced by build-rpms.sh / build-debs.sh):
#   source /usr/local/bin/fetch-ceph-source.sh
#   fetch_ceph_source "/tmp/ceph-src-work"
#
# Exports on return:
#   CEPH_SOURCE_MODE      ("tarball" or "git")
#   CEPH_TARBALL          (absolute path to ceph-<ver>.tar.{gz,bz2})
#   CEPH_EFFECTIVE_VER    (version string matching top-level dir ceph-<ver>/)
#   CEPH_RESOLVED_SHA     (40-char commit SHA in git mode, empty in tarball mode)

fetch_ceph_source() {
  local work_base="${1:?work_base directory required}"
  mkdir -p "${work_base}"

  local git_url="${CEPH_GIT_URL:-}"
  local git_ref="${CEPH_GIT_REF:-${CEPH_REF:-}}"
  local git_sha="${CEPH_GIT_SHA:-}"

  if [[ -n "${git_url}" ]]; then
    CEPH_SOURCE_MODE="git"
    local repo_dir="${work_base}/ceph-git"
    rm -rf "${repo_dir}"

    if [[ -z "${git_ref}" && -z "${git_sha}" ]]; then
      echo "ERROR: CEPH_GIT_URL is set (${git_url}) but neither CEPH_GIT_REF nor CEPH_GIT_SHA was provided" >&2
      return 1
    fi

    echo "==> Cloning ${git_url} (ref=${git_ref:-<sha-only>}, sha=${git_sha:-<head>})..."
    # Use a blobless clone (--filter=blob:none) so all commit history and v* tags
    # are present for `git describe --long --match 'v*'` inside ./make-dist
    # without downloading historical file blobs.
    git clone --filter=blob:none --no-checkout "${git_url}" "${repo_dir}"

    (
      cd "${repo_dir}"
      if [[ -n "${git_ref}" ]]; then
        git fetch --tags origin "${git_ref}" || git fetch --tags origin "refs/heads/${git_ref}" || true
      fi
      if [[ -n "${git_sha}" ]]; then
        git fetch --tags origin "${git_sha}" || true
        git checkout --detach "${git_sha}"
      else
        git checkout --detach FETCH_HEAD 2>/dev/null || git checkout --detach "origin/${git_ref}" 2>/dev/null || git checkout --detach "${git_ref}"
      fi

      resolved_sha="$(git rev-parse HEAD)"
      echo "==> Checked out ${resolved_sha} ($(git describe --long --match 'v*' 2>/dev/null || echo 'no-v-tag'))"

      # Run upstream Ceph ./make-dist to populate submodules, boost/liburing/pmdk,
      # dashboard frontend, src/.git_version, and ceph.spec into ceph-<ver>.tar.bz2.
      echo "==> Running ./make-dist..."
      ./make-dist
    )

    CEPH_RESOLVED_SHA="$(git -C "${repo_dir}" rev-parse HEAD)"
    local produced
    produced="$(find "${repo_dir}" -maxdepth 1 -type f -name 'ceph-*.tar.bz2' | head -n 1)"
    if [[ -z "${produced}" || ! -f "${produced}" ]]; then
      echo "ERROR: ./make-dist did not produce a ceph-*.tar.bz2 tarball in ${repo_dir}" >&2
      return 1
    fi

    CEPH_TARBALL="${work_base}/$(basename "${produced}")"
    mv "${produced}" "${CEPH_TARBALL}"
    CEPH_EFFECTIVE_VER="$(basename "${CEPH_TARBALL}")"
    CEPH_EFFECTIVE_VER="${CEPH_EFFECTIVE_VER#ceph-}"
    CEPH_EFFECTIVE_VER="${CEPH_EFFECTIVE_VER%.tar.bz2}"

    # Free the git checkout now that the self-contained tarball is built.
    rm -rf "${repo_dir}"
    echo "==> Built distribution tarball ${CEPH_TARBALL} (version=${CEPH_EFFECTIVE_VER}, sha=${CEPH_RESOLVED_SHA})"
  else
    CEPH_SOURCE_MODE="tarball"
    CEPH_RESOLVED_SHA=""
    : "${CEPH_VERSION:?CEPH_VERSION must be set in tarball mode (e.g. 20.2.6)}"
    CEPH_EFFECTIVE_VER="${CEPH_VERSION}"

    local tarball_gz="ceph-${CEPH_VERSION}.tar.gz"
    local tarball_bz2="ceph-${CEPH_VERSION}.tar.bz2"
    local prefetch_dir="/prefetch/output/deps/generic"

    if [[ -f "${prefetch_dir}/${tarball_gz}" ]]; then
      CEPH_TARBALL="${prefetch_dir}/${tarball_gz}"
    elif [[ -f "${prefetch_dir}/${tarball_bz2}" ]]; then
      CEPH_TARBALL="${prefetch_dir}/${tarball_bz2}"
    elif [[ -f "/tmp/${tarball_gz}" ]]; then
      CEPH_TARBALL="/tmp/${tarball_gz}"
    elif [[ -f "/tmp/${tarball_bz2}" ]]; then
      CEPH_TARBALL="/tmp/${tarball_bz2}"
    else
      echo "Prefetched tarball not found in ${prefetch_dir}; downloading ${tarball_gz} for local dev build..."
      curl -fsSL "https://download.ceph.com/tarballs/${tarball_gz}" -o "${work_base}/${tarball_gz}"
      CEPH_TARBALL="${work_base}/${tarball_gz}"
    fi
  fi

  export CEPH_SOURCE_MODE CEPH_TARBALL CEPH_EFFECTIVE_VER CEPH_RESOLVED_SHA
}
