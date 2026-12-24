#!/usr/bin/env python3
"""Keyless OpenPGP (RFC 4880 v4) signer backed by HashiCorp Vault Transit.

Authenticates to Vault via a projected Kubernetes ServiceAccount JWT
(Vault JWT or Kubernetes auth backend) and performs all RSA signing inside
Vault's built-in `transit` secrets engine so private key material never
leaves Vault and no custom Vault plugins or static GPG Secrets are needed.

Supports:
  - export-pubkey  : emits a deterministic self-signed ASCII-armored public key
                     (keys/release.asc) usable by rpm --import, dnf, gpg, apt
  - sign-binary    : emits a raw binary RFC 4880 detached signature (for rpmsign)
  - sign-detached  : emits an ASCII-armored detached signature (for APT Release.gpg)
  - clearsign      : emits an ASCII clearsigned document (for APT InRelease)
  - login          : exchanges a projected K8s ServiceAccount JWT for a Vault token

Environment variables:
  VAULT_ADDR           Vault base URL (e.g. https://vault.example.com)
  VAULT_TOKEN          Vault client token (obtained via `login` subcommand)
  VAULT_NAMESPACE      Optional Vault Enterprise namespace header
  VAULT_CACERT         Optional path to custom Vault CA PEM bundle
  VAULT_TRANSIT_MOUNT  Transit mount path (default: transit)
  VAULT_TRANSIT_KEY    Transit RSA key name (e.g. ceph-pkg-staging)
  VAULT_KEY_UID        OpenPGP User ID string for exported public key
"""

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import json
import os
import pathlib
import ssl
import struct
import sys
import time
import urllib.error
import urllib.request


# ---------------------------------------------------------------------------
# Minimal ASN.1 DER parser for RSA SubjectPublicKeyInfo (zero external deps)
# ---------------------------------------------------------------------------

def _der_read_tlv(buf: bytes, offset: int) -> tuple[int, bytes, int]:
    tag = buf[offset]
    offset += 1
    length = buf[offset]
    offset += 1
    if length & 0x80:
        nbytes = length & 0x7F
        length = int.from_bytes(buf[offset : offset + nbytes], "big")
        offset += nbytes
    val = buf[offset : offset + length]
    return tag, val, offset + length


def parse_rsa_spki_pem(pem_text: str) -> tuple[bytes, bytes]:
    """Return unsigned big-endian (modulus_n, exponent_e) from an RSA SPKI PEM."""
    b64 = "".join(
        line.strip()
        for line in pem_text.splitlines()
        if line.strip() and not line.startswith("-----")
    )
    der = base64.b64decode(b64)
    tag, spki, _ = _der_read_tlv(der, 0)
    if tag != 0x30:
        raise ValueError("Expected outer SEQUENCE in SPKI")
    # Skip AlgorithmIdentifier SEQUENCE, read BIT STRING
    _, _, pos = _der_read_tlv(spki, 0)
    tag, bitstring, _ = _der_read_tlv(spki, pos)
    if tag != 0x03 or bitstring[0] != 0x00:
        raise ValueError("Expected BIT STRING with 0 unused bits in SPKI")
    rsa_der = bitstring[1:]
    tag, rsa_seq, _ = _der_read_tlv(rsa_der, 0)
    if tag != 0x30:
        raise ValueError("Expected RSAPublicKey SEQUENCE")
    tag_n, n_bytes, pos = _der_read_tlv(rsa_seq, 0)
    tag_e, e_bytes, _ = _der_read_tlv(rsa_seq, pos)
    if tag_n != 0x02 or tag_e != 0x02:
        raise ValueError("Expected INTEGER modulus and exponent")
    n_bytes = n_bytes.lstrip(b"\x00") or b"\x00"
    e_bytes = e_bytes.lstrip(b"\x00") or b"\x00"
    return n_bytes, e_bytes


# ---------------------------------------------------------------------------
# Vault HTTP API client (stdlib urllib only)
# ---------------------------------------------------------------------------

def _ssl_context() -> ssl.SSLContext | None:
    cacert = os.environ.get("VAULT_CACERT", "").strip()
    if cacert:
        return ssl.create_default_context(cafile=cacert)
    if os.environ.get("VAULT_SKIP_VERIFY", "").lower() == "true":
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    return None


def vault_request(
    method: str,
    path: str,
    payload: dict | None = None,
    require_token: bool = True,
) -> dict:
    addr = os.environ.get("VAULT_ADDR", "").rstrip("/")
    if not addr:
        raise RuntimeError("VAULT_ADDR environment variable must be set")
    url = f"{addr}/v1/{path.lstrip('/')}"
    headers = {"Accept": "application/json"}
    if require_token:
        token = os.environ.get("VAULT_TOKEN", "").strip()
        if not token:
            raise RuntimeError("VAULT_TOKEN environment variable must be set")
        headers["X-Vault-Token"] = token
    ns = os.environ.get("VAULT_NAMESPACE", "").strip()
    if ns:
        headers["X-Vault-Namespace"] = ns

    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, context=_ssl_context(), timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Vault API {method} {path} failed (HTTP {exc.code}): {body}") from exc


def vault_jwt_login(auth_mount: str, role: str, jwt_path: str) -> str:
    jwt_token = pathlib.Path(jwt_path).read_text(encoding="utf-8").strip()
    if not jwt_token:
        raise RuntimeError(f"Projected ServiceAccount JWT file is empty: {jwt_path}")
    resp = vault_request(
        "POST",
        f"auth/{auth_mount.strip('/')}/login",
        payload={"role": role, "jwt": jwt_token},
        require_token=False,
    )
    client_token = resp.get("auth", {}).get("client_token", "")
    if not client_token:
        raise RuntimeError("Vault login succeeded but auth.client_token was missing")
    return client_token


def vault_get_transit_key(mount: str, key_name: str) -> tuple[int, int, bytes, bytes]:
    """Return (latest_version, creation_epoch, rsa_n_bytes, rsa_e_bytes)."""
    resp = vault_request("GET", f"{mount.strip('/')}/keys/{key_name}")
    data = resp["data"]
    key_type = data.get("type", "")
    if not key_type.startswith("rsa-"):
        raise RuntimeError(f"Vault transit key '{key_name}' has type '{key_type}'; expected rsa-2048/3072/4096")
    latest = int(data["latest_version"])
    ver_info = data["keys"][str(latest)]
    pem = ver_info["public_key"]
    creation_raw = ver_info.get("creation_time")
    if isinstance(creation_raw, (int, float)):
        created_ts = int(creation_raw)
    elif isinstance(creation_raw, str):
        # Handle RFC3339 timestamps with fractional seconds and 'Z' suffix.
        iso = creation_raw.replace("Z", "+00:00")
        if "." in iso:
            head, tail = iso.split(".", 1)
            tz_idx = next((i for i, ch in enumerate(tail) if ch in "+-"), len(tail))
            frac = tail[:tz_idx][:6].ljust(6, "0")
            iso = f"{head}.{frac}{tail[tz_idx:]}"
        created_ts = int(datetime.datetime.fromisoformat(iso).timestamp())
    else:
        raise RuntimeError(f"Unexpected creation_time in Vault key metadata: {creation_raw!r}")
    n_bytes, e_bytes = parse_rsa_spki_pem(pem)
    return latest, created_ts, n_bytes, e_bytes


def vault_transit_sign_sha256(mount: str, key_name: str, key_version: int, digest32: bytes) -> bytes:
    """Sign a 32-byte SHA-256 digest via Vault Transit RSA PKCS#1 v1.5."""
    resp = vault_request(
        "POST",
        f"{mount.strip('/')}/sign/{key_name}/sha2-256",
        payload={
            "input": base64.b64encode(digest32).decode("ascii"),
            "prehashed": True,
            "signature_algorithm": "pkcs1v15",
            "key_version": key_version,
        },
    )
    sig_str = resp["data"]["signature"]
    # Format: "vault:v<ver>:<base64_signature>"
    parts = sig_str.split(":", 2)
    if len(parts) != 3 or parts[0] != "vault":
        raise RuntimeError(f"Unexpected Vault transit signature format: {sig_str[:32]}...")
    return base64.b64decode(parts[2])


# ---------------------------------------------------------------------------
# RFC 4880 OpenPGP v4 packet & ASCII armor helpers
# ---------------------------------------------------------------------------

def encode_mpi(raw: bytes) -> bytes:
    stripped = raw.lstrip(b"\x00")
    if not stripped:
        return struct.pack(">H", 0)
    bit_len = (len(stripped) - 1) * 8 + stripped[0].bit_length()
    return struct.pack(">H", bit_len) + stripped


def encode_packet(tag: int, body: bytes) -> bytes:
    """Encode a new-format (RFC 4880 §4.2) OpenPGP packet."""
    header = bytes([0xC0 | (tag & 0x3F)])
    n = len(body)
    if n < 192:
        length = bytes([n])
    elif n < 8384:
        n2 = n - 192
        length = bytes([(n2 >> 8) + 192, n2 & 0xFF])
    else:
        length = b"\xFF" + struct.pack(">I", n)
    return header + length + body


def encode_subpacket(sub_type: int, data: bytes) -> bytes:
    n = 1 + len(data)
    if n < 192:
        length = bytes([n])
    elif n < 16320:
        n2 = n - 192
        length = bytes([(n2 >> 8) + 192, n2 & 0xFF])
    else:
        length = b"\xFF" + struct.pack(">I", n)
    return length + bytes([sub_type]) + data


def crc24(data: bytes) -> int:
    crc = 0xB704CE
    for b in data:
        crc ^= b << 16
        for _ in range(8):
            crc <<= 1
            if crc & 0x1000000:
                crc ^= 0x1864CFB
    return crc & 0xFFFFFF


def ascii_armor(block_type: str, data: bytes) -> str:
    b64 = base64.b64encode(data).decode("ascii")
    lines = [b64[i : i + 64] for i in range(0, len(b64), 64)]
    c = crc24(data)
    crc_b64 = base64.b64encode(struct.pack(">I", c)[1:]).decode("ascii")
    return (
        f"-----BEGIN {block_type}-----\n\n"
        + "\n".join(lines)
        + f"\n={crc_b64}\n"
        + f"-----END {block_type}-----\n"
    )


def build_pubkey_body(created_ts: int, n_bytes: bytes, e_bytes: bytes) -> tuple[bytes, bytes, bytes]:
    """Return (pubkey_body, v4_fingerprint_20b, key_id_8b)."""
    # Algorithm 1 = RSA (Encrypt or Sign) for universal RPM & GnuPG compatibility.
    pub_body = (
        struct.pack(">BIB", 4, created_ts, 1)
        + encode_mpi(n_bytes)
        + encode_mpi(e_bytes)
    )
    fp_input = b"\x99" + struct.pack(">H", len(pub_body)) + pub_body
    fingerprint = hashlib.sha1(fp_input).digest()
    return pub_body, fingerprint, fingerprint[12:20]


def make_signature_packet(
    mount: str,
    key_name: str,
    key_version: int,
    fingerprint: bytes,
    key_id: bytes,
    sig_type: int,
    hash_prefix: bytes,
    sig_ts: int,
    extra_hashed_subpackets: bytes = b"",
) -> bytes:
    hashed_subs = (
        encode_subpacket(33, b"\x04" + fingerprint)
        + encode_subpacket(2, struct.pack(">I", sig_ts))
        + extra_hashed_subpackets
    )
    unhashed_subs = encode_subpacket(16, key_id)

    # v4, sig_type, pub_algo=1 (RSA), hash_algo=8 (SHA-256)
    sig_header = (
        struct.pack(">BBBBH", 4, sig_type, 1, 8, len(hashed_subs))
        + hashed_subs
    )
    trailer = struct.pack(">BBI", 4, 0xFF, len(sig_header))

    h = hashlib.sha256()
    h.update(hash_prefix)
    h.update(sig_header)
    h.update(trailer)
    digest = h.digest()

    raw_sig = vault_transit_sign_sha256(mount, key_name, key_version, digest)
    sig_body = (
        sig_header
        + struct.pack(">H", len(unhashed_subs))
        + unhashed_subs
        + digest[:2]
        + encode_mpi(raw_sig)
    )
    return encode_packet(2, sig_body)


def export_public_key(mount: str, key_name: str, uid: str) -> tuple[str, str]:
    """Return (armored_pubkey, uppercase_hex_fingerprint)."""
    key_ver, created_ts, n_bytes, e_bytes = vault_get_transit_key(mount, key_name)
    pub_body, fp, key_id = build_pubkey_body(created_ts, n_bytes, e_bytes)
    uid_bytes = uid.encode("utf-8")

    # RFC 4880 §5.2.4 positive certification (0x13) over public key + User ID.
    cert_prefix = (
        b"\x99"
        + struct.pack(">H", len(pub_body))
        + pub_body
        + b"\xB4"
        + struct.pack(">I", len(uid_bytes))
        + uid_bytes
    )
    extra_subs = (
        encode_subpacket(27, b"\x03")              # Key Flags: Certify + Sign
        + encode_subpacket(21, b"\x08\x0A\x09")    # Preferred Hash: SHA256, SHA512, SHA384
        + encode_subpacket(30, b"\x01")            # Features: MDC
    )
    self_sig_pkt = make_signature_packet(
        mount=mount,
        key_name=key_name,
        key_version=key_ver,
        fingerprint=fp,
        key_id=key_id,
        sig_type=0x13,
        hash_prefix=cert_prefix,
        sig_ts=created_ts,
        extra_hashed_subpackets=extra_subs,
    )
    raw_key = encode_packet(6, pub_body) + encode_packet(13, uid_bytes) + self_sig_pkt
    return ascii_armor("PGP PUBLIC KEY BLOCK", raw_key), fp.hex().upper()


def sign_binary_file(mount: str, key_name: str, input_file: str) -> bytes:
    key_ver, created_ts, n_bytes, e_bytes = vault_get_transit_key(mount, key_name)
    _, fp, key_id = build_pubkey_body(created_ts, n_bytes, e_bytes)
    payload = sys.stdin.buffer.read() if input_file == "-" else pathlib.Path(input_file).read_bytes()
    return make_signature_packet(
        mount=mount,
        key_name=key_name,
        key_version=key_ver,
        fingerprint=fp,
        key_id=key_id,
        sig_type=0x00,
        hash_prefix=payload,
        sig_ts=int(time.time()),
    )


def clearsign_text(mount: str, key_name: str, input_path: pathlib.Path) -> str:
    """Produce an RFC 4880 §7 clearsigned document (e.g. APT InRelease)."""
    key_ver, created_ts, n_bytes, e_bytes = vault_get_transit_key(mount, key_name)
    _, fp, key_id = build_pubkey_body(created_ts, n_bytes, e_bytes)
    text = input_path.read_text(encoding="utf-8")
    # Split preserving lines without line terminators.
    raw_lines = text.splitlines()
    # RFC 4880 §7.1: strip trailing spaces/tabs and join with CRLF (no final CRLF in hash).
    canon_bytes = "\r\n".join(line.rstrip(" \t") for line in raw_lines).encode("utf-8")
    sig_pkt = make_signature_packet(
        mount=mount,
        key_name=key_name,
        key_version=key_ver,
        fingerprint=fp,
        key_id=key_id,
        sig_type=0x01,
        hash_prefix=canon_bytes,
        sig_ts=int(time.time()),
    )
    # RFC 4880 §7.1 dash-escaping for lines beginning with '-'.
    escaped_lines = [("- " + line if line.startswith("-") else line) for line in raw_lines]
    body_text = "\n".join(escaped_lines) + "\n"
    return (
        "-----BEGIN PGP SIGNED MESSAGE-----\n"
        "Hash: SHA256\n\n"
        + body_text
        + ascii_armor("PGP SIGNATURE", sig_pkt)
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Keyless Vault Transit OpenPGP signer")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_login = sub.add_parser("login", help="Authenticate to Vault using a projected K8s ServiceAccount JWT")
    p_login.add_argument("--auth-mount", default=os.environ.get("VAULT_AUTH_MOUNT", "jwt"))
    p_login.add_argument("--role", required=True)
    p_login.add_argument("--jwt-file", default="/var/run/secrets/vault-jwt/token")

    p_pub = sub.add_parser("export-pubkey", help="Export self-signed ASCII-armored OpenPGP public key")
    p_pub.add_argument("--output", required=True)
    p_pub.add_argument("--uid", default=os.environ.get("VAULT_KEY_UID", "Ceph Konflux Release Signing Key <ceph-maintainers@ceph.io>"))
    p_pub.add_argument("--print-fingerprint", action="store_true")

    p_bin = sub.add_parser("sign-binary", help="Create raw binary OpenPGP detached signature (for rpmsign)")
    p_bin.add_argument("input_file")
    p_bin.add_argument("output_file")

    p_det = sub.add_parser("sign-detached", help="Create ASCII-armored detached signature (for Release.gpg)")
    p_det.add_argument("input_file")
    p_det.add_argument("output_file")

    p_clr = sub.add_parser("clearsign", help="Create clearsigned OpenPGP document (for InRelease)")
    p_clr.add_argument("input_file")
    p_clr.add_argument("output_file")

    args = parser.parse_args()
    mount = os.environ.get("VAULT_TRANSIT_MOUNT", "transit")
    key_name = os.environ.get("VAULT_TRANSIT_KEY", "")

    if args.cmd == "login":
        token = vault_jwt_login(args.auth_mount, args.role, args.jwt_file)
        print(token)
        return 0

    if not key_name:
        sys.exit("ERROR: VAULT_TRANSIT_KEY environment variable must be set")

    if args.cmd == "export-pubkey":
        armored, fp = export_public_key(mount, key_name, args.uid)
        pathlib.Path(args.output).write_text(armored, encoding="utf-8")
        if args.print_fingerprint:
            print(fp)
    elif args.cmd == "sign-binary":
        sig = sign_binary_file(mount, key_name, args.input_file)
        if args.output_file == "-":
            sys.stdout.buffer.write(sig)
        else:
            pathlib.Path(args.output_file).write_bytes(sig)
    elif args.cmd == "sign-detached":
        sig = sign_binary_file(mount, key_name, args.input_file)
        pathlib.Path(args.output_file).write_text(ascii_armor("PGP SIGNATURE", sig), encoding="utf-8")
    elif args.cmd == "clearsign":
        signed = clearsign_text(mount, key_name, pathlib.Path(args.input_file))
        pathlib.Path(args.output_file).write_text(signed, encoding="utf-8")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
