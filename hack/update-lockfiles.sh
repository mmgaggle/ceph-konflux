#!/usr/bin/env bash
set -euo pipefail

# Regenerate multi-arch rpms.lock.yaml files using rpm-lockfile-prototype.
# Usage:
#   ./hack/update-lockfiles.sh                    # update all RPM targets
#   ./hack/update-lockfiles.sh tentacle-rocky10   # update a specific target

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=(squid-c9s tentacle-c9s tentacle-rocky10)
fi

LOCKFILE_IMAGE="${RPM_LOCKFILE_IMAGE:-localhost/rpm-lockfile-prototype:latest}"
CONTAINER_ENGINE="${CONTAINER_ENGINE:-podman}"

run_lockfile_tool() {
  local dir="$1"
  if command -v rpm-lockfile-prototype >/dev/null 2>&1; then
    (cd "${dir}" && rpm-lockfile-prototype --outfile=rpms.lock.yaml rpms.in.yaml)
    return
  fi

  if ! "${CONTAINER_ENGINE}" image exists "${LOCKFILE_IMAGE}"; then
    echo "Building ${LOCKFILE_IMAGE} from upstream konflux-ci/rpm-lockfile-prototype..."
    curl -fsSL https://raw.githubusercontent.com/konflux-ci/rpm-lockfile-prototype/refs/heads/main/Containerfile \
      | "${CONTAINER_ENGINE}" build -t "${LOCKFILE_IMAGE}" -
  fi

  "${CONTAINER_ENGINE}" run --rm \
    -v "${dir}:/work:Z" \
    "${LOCKFILE_IMAGE}" \
    --outfile=rpms.lock.yaml rpms.in.yaml
}

for target in "${TARGETS[@]}"; do
  target_dir="${REPO_ROOT}/${target}"
  if [[ ! -f "${target_dir}/rpms.in.yaml" ]]; then
    echo "ERROR: ${target_dir}/rpms.in.yaml not found" >&2
    exit 1
  fi
  echo "==> Resolving RPM lockfile for ${target}..."
  run_lockfile_tool "${target_dir}"
  echo "==> Wrote ${target_dir}/rpms.lock.yaml"
done
