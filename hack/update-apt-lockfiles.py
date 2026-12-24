#!/usr/bin/env python3
"""Resolve multi-arch Ubuntu APT dependencies into Hermeto generic lockfiles.

Modes:
  resolve [target ...]
      Resolves the full transitive .deb dependency closure for amd64 and arm64
      against the pinned base image's /var/lib/dpkg/status (without QEMU),
      writing Hermeto v1.0 artifacts.lock.yaml plus debs-amd64.list and
      debs-arm64.list for each target directory.

  fetch --target <dir> --arch <amd64|arm64> --output <dir>
      Downloads and SHA-256 verifies the target architecture's .deb artifacts
      from artifacts.lock.yaml into <output>/deps/generic/ so local `podman
      build --network none` mirrors Konflux/Hermeto hermetic execution.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import os
import pathlib
import shlex
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

try:
    import yaml
except ImportError as exc:
    sys.exit(f"PyYAML is required (python3-pyyaml / pip install pyyaml): {exc}")

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_TARGETS = (
    "squid-ubuntu2204",
    "tentacle-ubuntu2204",
    "tentacle-ubuntu2404",
)
CONTAINER_ENGINE = os.environ.get("CONTAINER_ENGINE", "podman")


def run(cmd: list[str], *, capture: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def extract_dpkg_status(base_image: str, arch: str, dest: pathlib.Path) -> None:
    """Extract /var/lib/dpkg/status from the pinned base image for `arch` without running it."""
    run([CONTAINER_ENGINE, "pull", "--quiet", "--platform", f"linux/{arch}", base_image], capture=True)
    cid = run(
        [CONTAINER_ENGINE, "create", "--platform", f"linux/{arch}", base_image, "/bin/true"],
        capture=True,
    ).stdout.strip()
    try:
        run([CONTAINER_ENGINE, "cp", f"{cid}:/var/lib/dpkg/status", str(dest)])
    finally:
        subprocess.run([CONTAINER_ENGINE, "rm", "-f", cid], check=False, stdout=subprocess.DEVNULL)


def ubuntu_mirror_for_arch(arch: str) -> str:
    if arch == "amd64":
        return "https://archive.ubuntu.com/ubuntu"
    return "https://ports.ubuntu.com/ubuntu-ports"


def resolve_arch_uris(
    *,
    base_image: str,
    codename: str,
    ceph_repo: str,
    ceph_key_path: pathlib.Path,
    arch: str,
    packages: list[str],
    status_file: pathlib.Path,
) -> list[tuple[str, str, str]]:
    """Return list of (download_url, deb_basename, sha256_hex) for `arch`."""
    mirror = ubuntu_mirror_for_arch(arch)
    sources_list = "\n".join(
        [
            f"deb [arch={arch}] {mirror} {codename} main universe",
            f"deb [arch={arch}] {mirror} {codename}-updates main universe",
            f"deb [arch={arch}] {mirror} {codename}-security main universe",
            f"deb [arch={arch} signed-by=/work/ceph-release.asc] {ceph_repo} {codename} main",
        ]
    ) + "\n"
    prefs = (
        "Package: *\n"
        'Pin: origin "download.ceph.com"\n'
        "Pin-Priority: 900\n"
    )

    with tempfile.TemporaryDirectory(prefix=f"apt-solve-{codename}-{arch}-") as tmp:
        tmp_path = pathlib.Path(tmp)
        (tmp_path / "target.list").write_text(sources_list, encoding="utf-8")
        (tmp_path / "ceph.pref").write_text(prefs, encoding="utf-8")
        (tmp_path / "status").write_bytes(status_file.read_bytes())
        (tmp_path / "ceph-release.asc").write_bytes(ceph_key_path.read_bytes())
        (tmp_path / "dump.awk").write_text(
            'FILENAME != "/tmp/uris.txt" {\n'
            '  if ($0 ~ /^Filename: /) { fn = $2 }\n'
            '  else if ($0 ~ /^SHA256: / && fn != "") { print "HASH\\t" fn "\\t" $2; fn = "" }\n'
            '  next\n'
            '}\n'
            '/^\x27/ {\n'
            '  url = $1\n'
            '  gsub(/^\x27|\x27$/, "", url)\n'
            '  print "URI\\t" url\n'
            '}\n',
            encoding="utf-8",
        )

        pkg_args = " ".join(shlex.quote(p) for p in packages)
        solver_script = f"""set -eu
export DEBIAN_FRONTEND=noninteractive
# Install CA bundle inside the ephemeral solver container only; target resolution
# uses the isolated /tmp/target-status copy extracted from the pinned base image.
apt-get -o APT::Sandbox::User=root -qq update >/dev/null
apt-get -o APT::Sandbox::User=root -qq install -y --no-install-recommends ca-certificates >/dev/null

cp /work/status /tmp/target-status
mkdir -p /tmp/empty-dir /tmp/target-lists/partial /tmp/target-cache/archives/partial

APT_OPTS="
  -o APT::Sandbox::User=root
  -o Acquire::GzipIndexes=false
  -o APT::Architecture={arch}
  -o APT::Architectures={arch}
  -o Dir::Etc::sourcelist=/work/target.list
  -o Dir::Etc::sourceparts=/tmp/empty-dir
  -o Dir::Etc::preferences=/work/ceph.pref
  -o Dir::Etc::preferencesparts=/tmp/empty-dir
  -o Dir::State::status=/tmp/target-status
  -o Dir::State::lists=/tmp/target-lists
  -o Dir::Cache=/tmp/target-cache
"
apt-get $APT_OPTS -qq update >/dev/null
apt-get $APT_OPTS install -y --no-install-recommends --print-uris -qq {pkg_args} > /tmp/uris.txt
apt-get $APT_OPTS indextargets --format '$(FILENAME)' "Identifier: Packages" \
  | xargs -r /usr/lib/apt/apt-helper cat-file > /tmp/all-packages.txt
awk -f /work/dump.awk /tmp/all-packages.txt /tmp/uris.txt
"""
        # Run solver natively on host arch (amd64) regardless of target arch.
        proc = subprocess.run(
            [
                CONTAINER_ENGINE,
                "run",
                "--rm",
                "--platform",
                "linux/amd64",
                "-v",
                f"{tmp_path}:/work:ro,Z",
                base_image,
                "sh",
                "-c",
                solver_script,
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if proc.returncode != 0:
            sys.stderr.write(proc.stderr)
            raise subprocess.CalledProcessError(proc.returncode, proc.args, proc.stdout, proc.stderr)

    hashes: dict[str, str] = {}
    urls: list[str] = []
    for line in proc.stdout.splitlines():
        if line.startswith("HASH\t"):
            _, rel_fn, digest = line.split("\t", 2)
            hashes[rel_fn] = digest.lower()
        elif line.startswith("URI\t"):
            urls.append(line.split("\t", 1)[1])

    results: list[tuple[str, str, str]] = []
    for url in urls:
        parsed_path = urllib.parse.unquote(urllib.parse.urlparse(url).path)
        idx = parsed_path.find("/pool/")
        if idx == -1:
            raise ValueError(f"Expected '/pool/' segment in APT URL: {url}")
        rel = parsed_path[idx + 1 :]
        if rel not in hashes:
            raise KeyError(f"No SHA256 found in verified Packages indices for {rel} ({url})")
        basename = pathlib.Path(parsed_path).name
        results.append((url, basename, hashes[rel]))

    if not results:
        raise RuntimeError(f"APT solver returned zero packages for {codename}/{arch}")
    return results


def resolve_target(target_dir: pathlib.Path) -> None:
    spec_path = target_dir / "apt.in.yaml"
    if not spec_path.exists():
        raise FileNotFoundError(f"Missing {spec_path}")

    spec = yaml.safe_load(spec_path.read_text(encoding="utf-8"))
    base_image: str = spec["base_image"]
    codename: str = spec["codename"]
    ceph_repo: str = spec["ceph_repo"]
    ceph_key: pathlib.Path = target_dir / spec["ceph_key"]
    arches: list[str] = list(spec["arches"])
    packages: list[str] = list(spec["packages"])

    # Map relative filename -> (download_url, sha256_hex), ensuring unique filename & url.
    artifacts_by_filename: dict[str, tuple[str, str]] = {}
    seen_urls: dict[str, str] = {}
    per_arch_files: dict[str, list[str]] = {}

    with tempfile.TemporaryDirectory(prefix=f"dpkg-status-{target_dir.name}-") as status_tmp:
        status_dir = pathlib.Path(status_tmp)
        for arch in arches:
            print(f"==> [{target_dir.name}] Extracting dpkg status for {arch}...")
            status_file = status_dir / f"status-{arch}"
            extract_dpkg_status(base_image, arch, status_file)

            print(f"==> [{target_dir.name}] Solving APT closure for {codename}/{arch}...")
            resolved = resolve_arch_uris(
                base_image=base_image,
                codename=codename,
                ceph_repo=ceph_repo,
                ceph_key_path=ceph_key,
                arch=arch,
                packages=packages,
                status_file=status_file,
            )

            arch_rel_paths: list[str] = []
            for url, basename, sha256_hex in resolved:
                if basename.endswith("_all.deb"):
                    rel_filename = f"all/{basename}"
                else:
                    rel_filename = f"{arch}/{basename}"

                if rel_filename in artifacts_by_filename:
                    prev_url, prev_sha = artifacts_by_filename[rel_filename]
                    if prev_sha != sha256_hex:
                        raise RuntimeError(
                            f"Checksum mismatch for shared artifact {rel_filename}: "
                            f"{prev_sha} ({prev_url}) vs {sha256_hex} ({url})"
                        )
                else:
                    if url in seen_urls:
                        raise RuntimeError(
                            f"Duplicate download_url {url} mapped to both "
                            f"{seen_urls[url]} and {rel_filename}"
                        )
                    artifacts_by_filename[rel_filename] = (url, sha256_hex)
                    seen_urls[url] = rel_filename

                arch_rel_paths.append(rel_filename)

            per_arch_files[arch] = sorted(set(arch_rel_paths))
            print(f"    {target_dir.name} [{arch}]: {len(per_arch_files[arch])} .deb packages")

    lock_doc = {
        "metadata": {"version": "1.0"},
        "artifacts": [
            {
                "download_url": url,
                "checksum": f"sha256:{sha256_hex}",
                "filename": rel_filename,
            }
            for rel_filename, (url, sha256_hex) in sorted(artifacts_by_filename.items())
        ],
    }

    lock_path = target_dir / "artifacts.lock.yaml"
    header = (
        f"# Auto-generated Hermeto generic lockfile for {target_dir.name}.\n"
        f"# Regenerate with: ./hack/update-apt-lockfiles.py resolve {target_dir.name}\n"
        "---\n"
    )
    lock_path.write_text(
        header + yaml.safe_dump(lock_doc, sort_keys=False),
        encoding="utf-8",
    )

    for arch, rel_paths in per_arch_files.items():
        list_path = target_dir / f"debs-{arch}.list"
        list_path.write_text("\n".join(rel_paths) + "\n", encoding="utf-8")

    print(
        f"==> Wrote {lock_path.relative_to(REPO_ROOT)} "
        f"({len(lock_doc['artifacts'])} total unique .deb artifacts)"
    )


def download_one(item: tuple[str, str, pathlib.Path]) -> None:
    url, expected_sha, dest = item
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        digest = hashlib.sha256(dest.read_bytes()).hexdigest()
        if digest == expected_sha:
            return
    with urllib.request.urlopen(url, timeout=60) as resp:
        data = resp.read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != expected_sha:
        raise RuntimeError(f"SHA256 mismatch for {url}: expected {expected_sha}, got {digest}")
    dest.write_bytes(data)


def fetch_for_local_build(target_dir: pathlib.Path, arch: str, output_dir: pathlib.Path) -> None:
    lock_doc = yaml.safe_load((target_dir / "artifacts.lock.yaml").read_text(encoding="utf-8"))
    needed = set((target_dir / f"debs-{arch}.list").read_text(encoding="utf-8").splitlines())
    generic_root = output_dir / "deps" / "generic"
    generic_root.mkdir(parents=True, exist_ok=True)

    jobs: list[tuple[str, str, pathlib.Path]] = []
    for art in lock_doc["artifacts"]:
        fn = art["filename"]
        if fn in needed:
            algo, expected_sha = art["checksum"].split(":", 1)
            if algo != "sha256":
                raise ValueError(f"Unsupported checksum algorithm: {algo}")
            jobs.append((art["download_url"], expected_sha, generic_root / fn))

    if len(jobs) != len(needed):
        raise RuntimeError(f"Expected {len(needed)} artifacts for {arch}, found {len(jobs)} in lockfile")

    print(f"==> Prefetching {len(jobs)} .deb artifacts for {target_dir.name} ({arch}) into {generic_root}...")
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(download_one, jobs))
    print("==> Local generic prefetch complete and SHA-256 verified.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_res = sub.add_parser("resolve", help="Resolve APT closures and write artifacts.lock.yaml")
    p_res.add_argument("targets", nargs="*", default=list(DEFAULT_TARGETS))

    p_fetch = sub.add_parser("fetch", help="Prefetch .deb artifacts locally for hermetic podman build")
    p_fetch.add_argument("--target", required=True)
    p_fetch.add_argument("--arch", default="amd64", choices=("amd64", "arm64"))
    p_fetch.add_argument("--output", required=True)

    args = parser.parse_args()
    if args.cmd == "resolve":
        for name in args.targets:
            resolve_target(REPO_ROOT / name)
    elif args.cmd == "fetch":
        fetch_for_local_build(REPO_ROOT / args.target, args.arch, pathlib.Path(args.output))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
