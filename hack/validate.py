#!/usr/bin/env python3
"""Validate Konflux, Tekton, Stage-1 packages, RGW release pipeline, and Stage-2 containers."""

from __future__ import annotations

import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

try:
    import yaml
except ImportError as exc:
    sys.exit(f"PyYAML is required to run validation (pip install pyyaml / python3-pyyaml): {exc}")

ROOT = pathlib.Path(__file__).resolve().parent.parent
RPM_TARGETS = ("squid-c9s", "tentacle-c9s", "tentacle-rocky10")
APT_TARGETS = ("squid-ubuntu2204", "tentacle-ubuntu2204", "tentacle-ubuntu2404")
ALL_TARGETS = RPM_TARGETS + APT_TARGETS
EXPECTED_RPM_ARCHES = {"x86_64", "aarch64"}
EXPECTED_APT_ARCHES = ("amd64", "arm64")
CHECKSUM_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
IAM_ROLE_ARN_RE = re.compile(r"^arn:aws:iam::[^:]*:role/.+$")


def load_yaml_docs(path: pathlib.Path) -> list[dict]:
    with path.open("r", encoding="utf-8") as fh:
        return [doc for doc in yaml.safe_load_all(fh) if doc is not None]


def parse_containerfile_packages(path: pathlib.Path) -> list[str]:
    text = path.read_text(encoding="utf-8")
    match = re.search(r'PACKAGES="(.*?)"', text, re.DOTALL)
    if not match:
        raise ValueError(f'Could not locate PACKAGES="..." block in {path}')
    tokens = []
    for raw in match.group(1).splitlines():
        cleaned = raw.strip().rstrip("\\").strip()
        if cleaned and not cleaned.startswith("#"):
            tokens.extend(cleaned.split())
    return tokens


def parse_containerfile_from(path: pathlib.Path) -> str:
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line.startswith("FROM "):
            return line.split()[1]
    raise ValueError(f"Missing FROM line in {path}")


def check_bash_syntax(script_text: str, label: str, errors: list[str]) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
        tf.write(script_text)
        tmp_path = pathlib.Path(tf.name)
    try:
        proc = subprocess.run(["bash", "-n", str(tmp_path)], text=True, capture_output=True)
        if proc.returncode != 0:
            errors.append(f"Bash syntax error in {label}: {proc.stderr.strip()}")
    finally:
        tmp_path.unlink(missing_ok=True)


def main() -> int:
    errors: list[str] = []

    # 1. Validate all YAML files parse cleanly.
    yaml_files = sorted(
        list(ROOT.glob(".tekton/**/*.yaml"))
        + list(ROOT.glob("konflux/**/*.yaml"))
        + list(ROOT.glob("packages/**/*.yaml"))
        + list(ROOT.glob("terraform/**/*.yaml"))
        + [ROOT / t / f for t in RPM_TARGETS for f in ("rpms.in.yaml", "rpms.lock.yaml")]
        + [ROOT / t / f for t in APT_TARGETS for f in ("apt.in.yaml", "artifacts.lock.yaml")]
    )
    for path in yaml_files:
        if not path.exists():
            errors.append(f"Missing expected file: {path.relative_to(ROOT)}")
            continue
        try:
            docs = load_yaml_docs(path)
            if not docs:
                errors.append(f"Empty YAML file: {path.relative_to(ROOT)}")
        except Exception as exc:
            errors.append(f"Invalid YAML in {path.relative_to(ROOT)}: {exc}")

    # 2. Validate renovate.json.
    try:
        json.loads((ROOT / "renovate.json").read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f"Invalid JSON in renovate.json: {exc}")

    # 3. Validate Kustomize resource and patch references.
    for kust in sorted(ROOT.glob("konflux/**/kustomization.yaml")):
        doc = load_yaml_docs(kust)[0]
        for res in doc.get("resources", []):
            if not (kust.parent / res).exists():
                errors.append(f"{kust.relative_to(ROOT)} references missing resource: {res}")
        for patch in doc.get("patches", []):
            if isinstance(patch, dict) and patch.get("path"):
                if not (kust.parent / patch["path"]).exists():
                    errors.append(f"{kust.relative_to(ROOT)} references missing patch: {patch['path']}")

    # 4. Validate Stage-2 PipelineRuns (hermetic, prefetch-input JSON, multi-arch).
    for target in ALL_TARGETS:
        expected_prefetch_type = "rpm" if target in RPM_TARGETS else "generic"
        for suffix in ("pull-request", "push"):
            pr_path = ROOT / ".tekton" / f"ceph-{target}-{suffix}.yaml"
            if not pr_path.exists():
                errors.append(f"Missing Stage-2 PipelineRun: {pr_path.relative_to(ROOT)}")
                continue
            doc = load_yaml_docs(pr_path)[0]
            params = {p["name"]: p["value"] for p in doc["spec"]["params"]}
            if params.get("hermetic") != "true":
                errors.append(f"{pr_path.name}: expected hermetic='true'")
            if params.get("path-context") != target:
                errors.append(f"{pr_path.name}: expected path-context='{target}'")
            platforms = set(params.get("build-platforms", []))
            if platforms != {"linux/x86_64", "linux/arm64"}:
                errors.append(f"{pr_path.name}: unexpected build-platforms={platforms}")
            try:
                prefetch = json.loads(params.get("prefetch-input", ""))
                if prefetch.get("type") != expected_prefetch_type or prefetch.get("path") != target:
                    errors.append(
                        f"{pr_path.name}: expected prefetch-input type={expected_prefetch_type} "
                        f"path={target}, got {prefetch}"
                    )
            except Exception as exc:
                errors.append(f"{pr_path.name}: invalid prefetch-input JSON: {exc}")

    # 5. Validate Stage-1 Package PipelineRuns, Containerfiles, scripts, and source tarball lockfiles.
    for rel in ("squid", "tentacle"):
        src_lock = ROOT / "packages" / f"{rel}-src" / "artifacts.lock.yaml"
        if not src_lock.exists():
            errors.append(f"Missing Stage-1 source lockfile: {src_lock.relative_to(ROOT)}")
        else:
            doc = load_yaml_docs(src_lock)[0]
            if doc.get("metadata", {}).get("version") != "1.0":
                errors.append(f"{src_lock.relative_to(ROOT)}: metadata.version must be '1.0'")
            arts = doc.get("artifacts", [])
            if not arts or not CHECKSUM_RE.match(arts[0].get("checksum", "")):
                errors.append(f"{src_lock.relative_to(ROOT)}: invalid artifact entry")
            else:
                print(f"OK: {src_lock.relative_to(ROOT)}: {arts[0]['filename']} ({arts[0]['checksum'][:20]}...)")

    for script_path in sorted((ROOT / "packages" / "scripts").glob("*.sh")):
        check_bash_syntax(script_path.read_text(encoding="utf-8"), str(script_path.relative_to(ROOT)), errors)

    for target in ALL_TARGETS:
        rel = "squid" if target.startswith("squid-") else "tentacle"
        pkg_cf = ROOT / "packages" / target / "Containerfile"
        if not pkg_cf.exists():
            errors.append(f"Missing Stage-1 Containerfile: {pkg_cf.relative_to(ROOT)}")
        else:
            cf_text = pkg_cf.read_text(encoding="utf-8")
            if "FROM scratch" not in cf_text:
                errors.append(f"{pkg_cf.relative_to(ROOT)}: expected 'FROM scratch' ADR-63 artifact stage")
            if 'io.konflux.artifact.type="ceph-packages"' not in cf_text:
                errors.append(f"{pkg_cf.relative_to(ROOT)}: missing io.konflux.artifact.type label")
            for required_arg in ("ARG CEPH_GIT_URL", "ARG CEPH_GIT_REF", "ARG CEPH_GIT_SHA", "fetch-ceph-source.sh"):
                if required_arg not in cf_text:
                    errors.append(f"{pkg_cf.relative_to(ROOT)}: missing git-branch build support ({required_arg})")

        for suffix in ("pull-request", "push"):
            pr_path = ROOT / ".tekton" / f"ceph-pkg-{target}-{suffix}.yaml"
            if not pr_path.exists():
                errors.append(f"Missing Stage-1 PipelineRun: {pr_path.relative_to(ROOT)}")
                continue
            doc = load_yaml_docs(pr_path)[0]
            params = {p["name"]: p["value"] for p in doc["spec"]["params"]}
            if params.get("path-context") != "packages":
                errors.append(f"{pr_path.name}: expected path-context='packages'")
            if params.get("dockerfile") != f"{target}/Containerfile":
                errors.append(f"{pr_path.name}: expected dockerfile='{target}/Containerfile'")
            try:
                prefetch = json.loads(params.get("prefetch-input", ""))
                if prefetch.get("type") != "generic" or prefetch.get("path") != f"packages/{rel}-src":
                    errors.append(f"{pr_path.name}: unexpected prefetch-input={prefetch}")
            except Exception as exc:
                errors.append(f"{pr_path.name}: invalid prefetch-input JSON: {exc}")

    # 6. Validate Stage-2 RPM targets (Containerfile <-> rpms.in.yaml parity + rpms.lock.yaml).
    for target in RPM_TARGETS:
        tdir = ROOT / target
        cf_pkgs = parse_containerfile_packages(tdir / "Containerfile")
        rpms_in = load_yaml_docs(tdir / "rpms.in.yaml")[0]
        in_pkgs = [p if isinstance(p, str) else p["name"] for p in rpms_in.get("packages", [])]

        if sorted(cf_pkgs) != sorted(in_pkgs):
            only_cf = sorted(set(cf_pkgs) - set(in_pkgs))
            only_in = sorted(set(in_pkgs) - set(cf_pkgs))
            errors.append(
                f"{target}: package mismatch between Containerfile and rpms.in.yaml "
                f"(only Containerfile={only_cf}, only rpms.in.yaml={only_in})"
            )

        for repofile in rpms_in.get("contentOrigin", {}).get("repofiles", []):
            if not (tdir / repofile).exists():
                errors.append(f"{target}/rpms.in.yaml references missing repofile: {repofile}")

        lock_path = tdir / "rpms.lock.yaml"
        if lock_path.exists():
            lock = load_yaml_docs(lock_path)[0]
            if lock.get("lockfileVersion") != 1:
                errors.append(f"{target}/rpms.lock.yaml: lockfileVersion must be 1")
            if lock.get("lockfileVendor") != "redhat":
                errors.append(f"{target}/rpms.lock.yaml: lockfileVendor must be 'redhat'")
            arches = {a["arch"]: a for a in lock.get("arches", [])}
            if set(arches.keys()) != EXPECTED_RPM_ARCHES:
                errors.append(
                    f"{target}/rpms.lock.yaml: expected arches {EXPECTED_RPM_ARCHES}, got {set(arches.keys())}"
                )
            for arch, entry in sorted(arches.items()):
                if not entry.get("packages"):
                    errors.append(f"{target}/rpms.lock.yaml ({arch}): packages list is empty")
                if not entry.get("source"):
                    errors.append(f"{target}/rpms.lock.yaml ({arch}): source (SRPM) list is empty")
                print(
                    f"OK: {target}/rpms.lock.yaml [{arch}]: "
                    f"{len(entry.get('packages', []))} binary RPMs, "
                    f"{len(entry.get('source', []))} SRPMs"
                )

    # 7. Validate Stage-2 Ubuntu APT targets (Containerfile <-> apt.in.yaml parity + Hermeto generic lockfile).
    for target in APT_TARGETS:
        tdir = ROOT / target
        cf_pkgs = parse_containerfile_packages(tdir / "Containerfile")
        cf_from = parse_containerfile_from(tdir / "Containerfile")
        apt_in = load_yaml_docs(tdir / "apt.in.yaml")[0]
        in_pkgs = list(apt_in.get("packages", []))

        if cf_from != apt_in.get("base_image"):
            errors.append(
                f"{target}: FROM image ({cf_from}) differs from apt.in.yaml base_image ({apt_in.get('base_image')})"
            )
        if sorted(cf_pkgs) != sorted(in_pkgs):
            only_cf = sorted(set(cf_pkgs) - set(in_pkgs))
            only_in = sorted(set(in_pkgs) - set(cf_pkgs))
            errors.append(
                f"{target}: package mismatch between Containerfile and apt.in.yaml "
                f"(only Containerfile={only_cf}, only apt.in.yaml={only_in})"
            )
        if not (tdir / apt_in["ceph_key"]).exists():
            errors.append(f"{target}/apt.in.yaml references missing key: {apt_in['ceph_key']}")

        lock_path = tdir / "artifacts.lock.yaml"
        if lock_path.exists():
            lock = load_yaml_docs(lock_path)[0]
            if lock.get("metadata", {}).get("version") not in ("1.0", "2.0"):
                errors.append(f"{target}/artifacts.lock.yaml: metadata.version must be '1.0' or '2.0'")
            artifacts = lock.get("artifacts", [])
            if not artifacts:
                errors.append(f"{target}/artifacts.lock.yaml: artifacts list is empty")
            urls: set[str] = set()
            filenames: set[str] = set()
            for art in artifacts:
                url = art.get("download_url", "")
                fn = art.get("filename", "")
                csum = art.get("checksum", "")
                if not url or not fn:
                    errors.append(f"{target}/artifacts.lock.yaml: artifact missing download_url or filename")
                if url in urls:
                    errors.append(f"{target}/artifacts.lock.yaml: duplicate download_url {url}")
                if fn in filenames:
                    errors.append(f"{target}/artifacts.lock.yaml: duplicate filename {fn}")
                if not CHECKSUM_RE.match(csum):
                    errors.append(f"{target}/artifacts.lock.yaml: invalid checksum {csum} for {fn}")
                urls.add(url)
                filenames.add(fn)

            arch_counts = []
            for arch in EXPECTED_APT_ARCHES:
                list_path = tdir / f"debs-{arch}.list"
                if not list_path.exists():
                    errors.append(f"Missing {list_path.relative_to(ROOT)}")
                    continue
                entries = [l.strip() for l in list_path.read_text(encoding="utf-8").splitlines() if l.strip()]
                missing = [e for e in entries if e not in filenames]
                if missing:
                    errors.append(f"{target}/debs-{arch}.list references files absent from artifacts.lock.yaml: {missing[:5]}")
                arch_counts.append(f"{arch}={len(entries)}")
            print(
                f"OK: {target}/artifacts.lock.yaml: {len(artifacts)} unique .deb artifacts "
                f"({', '.join(arch_counts)})"
            )

    # 8. Validate Components, NudgeConfig, Policies, ReleasePlans, and RGW Release Pipeline/Task.
    components: dict[str, dict] = {}
    for comp_file in sorted(ROOT.glob("konflux/tenant/component-*.yaml")):
        doc = load_yaml_docs(comp_file)[0]
        components[doc["metadata"]["name"]] = doc

    expected_stage1 = {f"ceph-pkg-{t}" for t in ALL_TARGETS}
    expected_stage2 = {f"ceph-{t}" for t in ALL_TARGETS}
    expected_all = expected_stage1 | expected_stage2
    if set(components.keys()) != expected_all:
        errors.append(f"Component mismatch: expected {sorted(expected_all)}, found {sorted(components.keys())}")

    # Validate NudgeConfig.
    nudge_path = ROOT / "konflux/tenant/nudge-config.yaml"
    if not nudge_path.exists():
        errors.append("Missing konflux/tenant/nudge-config.yaml")
    else:
        nd = load_yaml_docs(nudge_path)[0]
        if nd.get("apiVersion") != "appstudio.redhat.com/v1beta2" or nd.get("kind") != "NudgeConfig":
            errors.append("nudge-config.yaml must be appstudio.redhat.com/v1beta2 NudgeConfig")
        if nd.get("metadata", {}).get("name") != "nudge-config":
            errors.append("NudgeConfig metadata.name must always be 'nudge-config'")
        seen_pairs: set[tuple[str, str]] = set()
        for edge in nd.get("spec", {}).get("nudges", []):
            src, dst = edge.get("from", ""), edge.get("to", "")
            if src == dst:
                errors.append(f"NudgeConfig self-edge: {src}")
            if (src, dst) in seen_pairs:
                errors.append(f"NudgeConfig duplicate edge: {src} -> {dst}")
            seen_pairs.add((src, dst))
            if src not in components or dst not in components:
                errors.append(f"NudgeConfig references unknown component: {src} -> {dst}")

    # Inspect RGW release task for projected OIDC & Vault JWT volumes and optional static secrets.
    rgw_task_path = ROOT / "konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml"
    rgw_task_doc = load_yaml_docs(rgw_task_path)[0]
    rgw_task_volumes = {v["name"]: v for v in rgw_task_doc["spec"].get("volumes", [])}
    task_oidc_audience = None
    for src in rgw_task_volumes.get("rgw-oidc-token", {}).get("projected", {}).get("sources", []):
        if "serviceAccountToken" in src:
            task_oidc_audience = src["serviceAccountToken"].get("audience")
    if not task_oidc_audience:
        errors.append(
            f"{rgw_task_path.relative_to(ROOT)}: missing projected serviceAccountToken volume 'rgw-oidc-token'"
        )
    task_vault_audience = None
    for src in rgw_task_volumes.get("vault-jwt-token", {}).get("projected", {}).get("sources", []):
        if "serviceAccountToken" in src:
            task_vault_audience = src["serviceAccountToken"].get("audience")
    if not task_vault_audience:
        errors.append(
            f"{rgw_task_path.relative_to(ROOT)}: missing projected serviceAccountToken volume 'vault-jwt-token'"
        )
    if not rgw_task_volumes.get("rgw-credentials", {}).get("secret", {}).get("optional", False):
        errors.append(
            f"{rgw_task_path.relative_to(ROOT)}: volume 'rgw-credentials' must set optional: true for keyless OIDC STS"
        )
    if not rgw_task_volumes.get("gpg-signing-key", {}).get("secret", {}).get("optional", False):
        errors.append(
            f"{rgw_task_path.relative_to(ROOT)}: volume 'gpg-signing-key' must set optional: true for keyless Vault signing"
        )
    vault_signer = ROOT / "konflux/managed/pipelines/vault-gpg-sign.py"
    if not vault_signer.exists():
        errors.append("Missing konflux/managed/pipelines/vault-gpg-sign.py")
    else:
        try:
            compile(vault_signer.read_text(encoding="utf-8"), str(vault_signer), "exec")
        except SyntaxError as exc:
            errors.append(f"Python syntax error in {vault_signer.relative_to(ROOT)}: {exc}")

    # Validate EnterpriseContractPolicies, ReleasePlanAdmissions, and ReleasePlans.
    policies = {
        load_yaml_docs(p)[0]["metadata"]["name"]
        for p in sorted(ROOT.glob("konflux/managed/enterprise-contract-policy*.yaml"))
    }
    rpas = {}
    for rpa_file in sorted(ROOT.glob("konflux/managed/release-plan-admission-*.yaml")):
        doc = load_yaml_docs(rpa_file)[0]
        rpas[doc["metadata"]["name"]] = doc
        pol = doc["spec"].get("policy")
        if pol not in policies:
            errors.append(f"{rpa_file.name}: references unknown EnterpriseContractPolicy '{pol}'")
        apps = set(doc["spec"].get("applications", []))
        rpa_comps = {c["name"] for c in doc["spec"]["data"]["mapping"]["components"]}
        if "ceph-packages" in apps:
            if rpa_comps != expected_stage1:
                errors.append(f"{rpa_file.name}: Stage-1 mapping {sorted(rpa_comps)} != {sorted(expected_stage1)}")
            rgw_cfg = doc["spec"]["data"].get("rgw", {})
            for req_key in ("endpoint", "bucket"):
                if not rgw_cfg.get(req_key):
                    errors.append(f"{rpa_file.name}: missing spec.data.rgw.{req_key}")
            role_arn = rgw_cfg.get("roleArn", "")
            if role_arn:
                if not IAM_ROLE_ARN_RE.match(role_arn):
                    errors.append(f"{rpa_file.name}: invalid spec.data.rgw.roleArn '{role_arn}'")
                rpa_aud = rgw_cfg.get("oidcAudience")
                if rpa_aud and task_oidc_audience and rpa_aud != task_oidc_audience:
                    errors.append(
                        f"{rpa_file.name}: spec.data.rgw.oidcAudience ({rpa_aud}) != "
                        f"push-packages-to-rgw volume audience ({task_oidc_audience})"
                    )
            vault_cfg = rgw_cfg.get("vault") or {}
            if vault_cfg.get("address"):
                for vreq in ("role", "keyName"):
                    if not vault_cfg.get(vreq):
                        errors.append(f"{rpa_file.name}: missing spec.data.rgw.vault.{vreq}")
                vault_aud = vault_cfg.get("jwtAudience")
                if vault_aud and task_vault_audience and vault_aud != task_vault_audience:
                    errors.append(
                        f"{rpa_file.name}: spec.data.rgw.vault.jwtAudience ({vault_aud}) != "
                        f"push-packages-to-rgw volume audience ({task_vault_audience})"
                    )
            # Verify local pipeline pathInRepo exists.
            ref_params = {p["name"]: p["value"] for p in doc["spec"]["pipeline"]["pipelineRef"].get("params", [])}
            path_in_repo = ref_params.get("pathInRepo", "")
            if path_in_repo and not (ROOT / path_in_repo).exists():
                errors.append(f"{rpa_file.name}: pipeline pathInRepo not found: {path_in_repo}")
        elif "ceph" in apps:
            if rpa_comps != expected_stage2:
                errors.append(f"{rpa_file.name}: Stage-2 mapping {sorted(rpa_comps)} != {sorted(expected_stage2)}")

    for rp_file in sorted(ROOT.glob("konflux/tenant/release-plan-*.yaml")):
        doc = load_yaml_docs(rp_file)[0]
        rpa_name = doc["metadata"]["labels"].get("release.appstudio.openshift.io/releasePlanAdmission")
        if rpa_name not in rpas:
            errors.append(f"{rp_file.name}: referenced RPA '{rpa_name}' not found under konflux/managed/")
        if rp_file.name == "release-plan-packages-rgw-ci.yaml":
            if doc["metadata"]["labels"].get("release.appstudio.openshift.io/auto-release") != "false":
                errors.append(f"{rp_file.name}: expected auto-release='false' to avoid double-publishing staging snapshots")

    # Verify opt-in ceph-ci read-only Tekton Triggers overlay and keyless-slsa overlay exist.
    ceph_ci_dir = ROOT / "konflux/tenant/ceph-ci"
    for fname in ("kustomization.yaml", "rbac.yaml", "trigger-binding.yaml", "trigger-template.yaml", "event-listener.yaml"):
        if not (ceph_ci_dir / fname).exists():
            errors.append(f"Missing ceph-ci webhook manifest: konflux/tenant/ceph-ci/{fname}")

    keyless_dir = ROOT / "konflux/managed/keyless-slsa"
    for fname in ("kustomization.yaml", "patch-keyless-policy.yaml"):
        if not (keyless_dir / fname).exists():
            errors.append(f"Missing keyless-slsa overlay file: konflux/managed/keyless-slsa/{fname}")

    rgw_pipe_doc = load_yaml_docs(ROOT / "konflux/managed/pipelines/push-packages-to-rgw.yaml")[0]
    conforma_task = next(
        (t for t in rgw_pipe_doc["spec"].get("tasks", []) if t.get("name") == "verify-conforma"),
        None,
    )
    if not conforma_task:
        errors.append("konflux/managed/pipelines/push-packages-to-rgw.yaml: missing verify-conforma task")
    else:
        cp_names = {p["name"] for p in conforma_task.get("params", [])}
        for req_p in ("CERTIFICATE_IDENTITY", "CERTIFICATE_OIDC_ISSUER", "REKOR_HOST", "TUF_MIRROR"):
            if req_p not in cp_names:
                errors.append(
                    f"konflux/managed/pipelines/push-packages-to-rgw.yaml: verify-conforma missing keyless param {req_p}"
                )

    # Check bash syntax of the embedded scripts in integration tests and the RGW release task.
    for tekton_file in [
        ROOT / ".tekton/integration-tests/ceph-smoke-test.yaml",
        ROOT / ".tekton/integration-tests/ceph-packages-verify.yaml",
        ROOT / "konflux/managed/pipelines/tasks/push-packages-to-rgw.yaml",
    ]:
        doc = load_yaml_docs(tekton_file)[0]
        steps = []
        if doc["kind"] == "Task":
            steps = doc["spec"].get("steps", [])
        elif doc["kind"] == "Pipeline":
            for task in doc["spec"].get("tasks", []):
                steps.extend(task.get("taskSpec", {}).get("steps", []))
        for step in steps:
            script = step.get("script")
            if script and script.lstrip().startswith("#!/usr/bin/env bash"):
                check_bash_syntax(script, f"{tekton_file.relative_to(ROOT)}:{step['name']}", errors)

    # 9. Validate Terraform modules (Konflux Operator + Ceph RGW OIDC/STS) presence and formatting.
    tf_modules = {
        "terraform/konflux-operator": (
            "versions.tf",
            "variables.tf",
            "prerequisites.tf",
            "operator.tf",
            "ceph_bootstrap.tf",
            "dev_rgw.tf",
            "outputs.tf",
            "terraform.tfvars.example",
        ),
        "terraform/rgw-oidc": (
            "versions.tf",
            "variables.tf",
            "main.tf",
            "outputs.tf",
            "terraform.tfvars.example",
        ),
        "terraform/vault-gpg": (
            "versions.tf",
            "variables.tf",
            "main.tf",
            "outputs.tf",
            "terraform.tfvars.example",
        ),
    }
    for rel_dir, expected_files in tf_modules.items():
        mod_dir = ROOT / rel_dir
        for tf_name in expected_files:
            if not (mod_dir / tf_name).exists():
                errors.append(f"Missing Terraform file: {rel_dir}/{tf_name}")
    tf_bin = shutil.which("terraform")
    tf_root = ROOT / "terraform"
    if tf_bin and tf_root.exists():
        proc = subprocess.run(
            [tf_bin, f"-chdir={tf_root}", "fmt", "-recursive", "-check", "-diff"],
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0:
            errors.append(
                f"Terraform formatting mismatch under terraform/ (run 'make tf-fmt'):\n{proc.stdout.strip()}"
            )

    if errors:
        print("Validation FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"All checks passed ({len(expected_stage1)} Stage-1 package components, "
        f"{len(expected_stage2)} Stage-2 container components, RGW OIDC/STS release pipeline, "
        f"Terraform Konflux Operator & RGW OIDC modules, NudgeConfig, Kustomize, and lockfiles)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
