#!/usr/bin/env python3
"""Switch Stage-2 Ceph container configs to consume packages from Ceph RGW S3.

Updates:
  - RPM targets (squid-c9s, tentacle-c9s, tentacle-rocky10): points the Ceph
    RPM + noarch + SRPMS repo entries to <rgw-url>/rpm-<release>/el<9|10>/
    while retaining CentOS Storage SIG NFS-Ganesha repos.
  - Ubuntu targets (squid-ubuntu2204, tentacle-ubuntu2204, tentacle-ubuntu2404):
    updates apt.in.yaml `ceph_repo` to <rgw-url>/debian-<release> and installs
    your RGW signing public key at keys/ceph-release.asc.

After running, regenerate lockfiles with: make lockfiles && make validate
"""

from __future__ import annotations

import argparse
import pathlib
import shutil
import sys

try:
    import yaml
except ImportError as exc:
    sys.exit(f"PyYAML is required (python3-pyyaml / pip install pyyaml): {exc}")

ROOT = pathlib.Path(__file__).resolve().parent.parent

RPM_SPECS = {
    "squid-c9s": ("ceph-squid.repo", "squid", "el9", "nfsganesha-5", "5"),
    "tentacle-c9s": ("ceph-tentacle.repo", "tentacle", "el9", "nfsganesha-6", "6"),
    "tentacle-rocky10": ("ceph-tentacle.repo", "tentacle", "el10", "nfsganesha-7", "7"),
}

APT_SPECS = {
    "squid-ubuntu2204": "debian-squid",
    "tentacle-ubuntu2204": "debian-tentacle",
    "tentacle-ubuntu2404": "debian-tentacle",
}


def render_rpm_repo(rgw_base: str, release: str, el_ver: str, ganesha_dir: str, ganesha_ver: str, gpgcheck: int) -> str:
    stream = "9-stream" if el_ver == "el9" else "10-stream"
    gpg_line = (
        "gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Ceph-RGW"
        if gpgcheck == 1
        else "# gpgcheck disabled (provide --gpg-key to enable verification)"
    )
    return f"""# Ceph {release.capitalize()} packages published to Ceph RGW object storage
# (plus CentOS Storage SIG NFS-Ganesha {ganesha_ver}).

[ceph-{release}-rgw]
name=Ceph {release.capitalize()} (RGW) - $basearch
baseurl={rgw_base}/rpm-{release}/{el_ver}/$basearch/
gpgcheck={gpgcheck}
enabled=1
{gpg_line}

[ceph-{release}-rgw-noarch]
name=Ceph {release.capitalize()} (RGW) - noarch
baseurl={rgw_base}/rpm-{release}/{el_ver}/noarch/
gpgcheck={gpgcheck}
enabled=1
{gpg_line}

[ceph-{release}-rgw-source]
name=Ceph {release.capitalize()} (RGW) - Source
baseurl={rgw_base}/rpm-{release}/{el_ver}/SRPMS/
gpgcheck={gpgcheck}
enabled=1
{gpg_line}

[centos-nfs-ganesha-{ganesha_ver}]
name=CentOS Stream {stream.split('-')[0]} - Storage SIG - NFS-Ganesha {ganesha_ver}
baseurl=https://mirror.stream.centos.org/SIGs/{stream}/storage/$basearch/{ganesha_dir}/
gpgcheck=1
enabled=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-Storage

[centos-nfs-ganesha-{ganesha_ver}-source]
name=CentOS Stream {stream.split('-')[0]} - Storage SIG - NFS-Ganesha {ganesha_ver} - Source
baseurl=https://mirror.stream.centos.org/SIGs/{stream}/storage/source/{ganesha_dir}/
gpgcheck=1
enabled=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-Storage
"""


def ensure_rpm_key_in_containerfile(cf_path: pathlib.Path, dry_run: bool) -> None:
    text = cf_path.read_text(encoding="utf-8")
    if "RPM-GPG-KEY-Ceph-RGW" in text:
        return
    updated = text.replace(
        "COPY keys/RPM-GPG-KEY-CentOS-SIG-Storage ",
        "COPY keys/RPM-GPG-KEY-Ceph-RGW keys/RPM-GPG-KEY-CentOS-SIG-Storage ",
        1,
    ).replace(
        "        /etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-Storage \\\n",
        "        /etc/pki/rpm-gpg/RPM-GPG-KEY-Ceph-RGW \\\n        /etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-Storage \\\n",
        1,
    )
    if dry_run:
        print(f"[dry-run] Would add RPM-GPG-KEY-Ceph-RGW import to {cf_path.relative_to(ROOT)}")
    else:
        cf_path.write_text(updated, encoding="utf-8")
        print(f"Updated {cf_path.relative_to(ROOT)} to import RPM-GPG-KEY-Ceph-RGW")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--rgw-url",
        required=True,
        help="Base HTTP(S) URL of your published RGW bucket/prefix (e.g. https://rgw.example.com/ceph-packages/staging)",
    )
    parser.add_argument(
        "--gpg-key",
        type=pathlib.Path,
        help="Path to ASCII-armored public GPG key (release.asc) exported by push-packages-to-rgw",
    )
    parser.add_argument("--dry-run", action="store_true", help="Print planned updates without modifying files")
    args = parser.parse_args()

    rgw_base = args.rgw_url.rstrip("/")
    gpgcheck = 1 if args.gpg_key else 0
    if args.gpg_key and not args.gpg_key.is_file():
        sys.exit(f"ERROR: GPG key file not found: {args.gpg_key}")

    for target, (repo_file, rel, el_ver, gan_dir, gan_ver) in RPM_SPECS.items():
        repo_path = ROOT / target / "repos" / repo_file
        rendered = render_rpm_repo(rgw_base, rel, el_ver, gan_dir, gan_ver, gpgcheck)
        if args.dry_run:
            print(f"[dry-run] Would rewrite {repo_path.relative_to(ROOT)} -> {rgw_base}/rpm-{rel}/{el_ver}/")
        else:
            repo_path.write_text(rendered, encoding="utf-8")
            print(f"Updated {repo_path.relative_to(ROOT)}")

        if args.gpg_key:
            key_dest = ROOT / target / "keys" / "RPM-GPG-KEY-Ceph-RGW"
            if args.dry_run:
                print(f"[dry-run] Would copy {args.gpg_key} -> {key_dest.relative_to(ROOT)}")
            else:
                shutil.copy2(args.gpg_key, key_dest)
            ensure_rpm_key_in_containerfile(ROOT / target / "Containerfile", args.dry_run)

    for target, deb_subpath in APT_SPECS.items():
        apt_in = ROOT / target / "apt.in.yaml"
        doc = yaml.safe_load(apt_in.read_text(encoding="utf-8"))
        new_repo = f"{rgw_base}/{deb_subpath}"
        if args.dry_run:
            print(f"[dry-run] Would set ceph_repo={new_repo} in {apt_in.relative_to(ROOT)}")
        else:
            raw = apt_in.read_text(encoding="utf-8")
            old_repo = doc["ceph_repo"]
            apt_in.write_text(raw.replace(f"ceph_repo: {old_repo}", f"ceph_repo: {new_repo}", 1), encoding="utf-8")
            print(f"Updated {apt_in.relative_to(ROOT)} -> {new_repo}")

        if args.gpg_key:
            key_dest = ROOT / target / "keys" / "ceph-release.asc"
            if args.dry_run:
                print(f"[dry-run] Would copy {args.gpg_key} -> {key_dest.relative_to(ROOT)}")
            else:
                shutil.copy2(args.gpg_key, key_dest)

    print("\nNext step: regenerate lockfiles against your RGW repos with: make lockfiles && make validate")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
