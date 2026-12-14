#!/usr/bin/env python3
"""Verify a full build and prepare versioned release assets without starting a VPN."""

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TAG_PATTERN = r"v[0-9]+\.[0-9]+\.[0-9]+(?:[-.][A-Za-z0-9][A-Za-z0-9.-]*)?"
DAEMONS = [
    "xl2tpd", "xl2tpd-control", "openvpn", "pptpd", "pptpctrl", "pptp",
    "ocserv", "ocserv-worker", "occtl", "openconnect", "vpnc-script", "telemt",
    "pppd-bundle.tgz", "libreswan-bundle.tgz", "accel-ppp-bundle.tgz",
    "strongswan-bundle.tgz", "sstpc-bundle.tgz", "sstp-pppd-plugin.so",
]
GEODATA = ["geoip.dat", "geosite.dat", "geoip_IR.dat", "geosite_IR.dat", "geoip_RU.dat", "geosite_RU.dat"]


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def command(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--repository", required=True)
    args = parser.parse_args()
    if not re.fullmatch(TAG_PATTERN, args.version):
        raise SystemExit("Version must look like v0.1.0 or v0.1.0-rc.1")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repository):
        raise SystemExit("Repository must be OWNER/REPO")
    binary = ROOT / "build/out/vpn-ui-amd64"
    if not binary.is_file():
        raise SystemExit("The full build has not produced the panel binary")
    with binary.open("rb") as stream:
        header = stream.read(20)
    if len(header) != 20 or header[:6] != b"\x7fELF\x02\x01" or struct.unpack("<H", header[18:20])[0] != 62:
        raise SystemExit("Expected an amd64 ELF binary")
    if command(str(binary), "-v") != args.version:
        raise SystemExit("Compiled version does not match the requested release")
    # Read symbols without executing the program's dynamic loader.
    symbols = command("readelf", "--version-info", str(binary))
    glibc = [tuple(map(int, item.split("."))) for item in re.findall(r"GLIBC_([0-9.]+)", symbols)]
    if glibc and max(glibc) > (2, 36):
        raise SystemExit("Binary requires glibc newer than Debian 12; build on ubuntu-22.04")
    required = [ROOT / "backend/bin/amd64" / name for name in DAEMONS]
    required += [ROOT / "corebundle/core/amd64/xray"]
    required += [ROOT / "corebundle/core" / name for name in GEODATA]
    required += [ROOT / "awgsrc/src/dkms.conf"]
    missing = [str(path.relative_to(ROOT)) for path in required if not path.is_file() or path.stat().st_size == 0]
    if missing:
        raise SystemExit("Refusing an incomplete release; missing: " + ", ".join(missing))
    lock = json.loads((ROOT / "scripts/engine-sources.json").read_text())
    for engine in lock["engines"]:
        actual = command("git", "-C", str(ROOT / engine["path"]), "rev-parse", "HEAD")
        if actual != engine["commit"]:
            raise SystemExit(f"Wrong engine commit: {engine['path']}")
    out = ROOT / "release-assets"
    if out.exists() and any(out.iterdir()):
        raise SystemExit("release-assets is nonempty; use a clean checkout")
    out.mkdir(exist_ok=True)
    asset = f"vpn-panel-{args.version}-linux-amd64"
    shutil.copy2(binary, out / asset)
    for name in ("install.sh", "LICENSE"):
        shutil.copy2(ROOT / name, out / name)
    manifest = {
        "schema": 1, "version": args.version, "repository": args.repository,
        "source_commit": os.environ.get("GITHUB_SHA") or command("git", "rev-parse", "HEAD"),
        "built_at_utc": datetime.now(timezone.utc).isoformat(),
        "go": command("go", "version"), "platform": "linux/amd64",
        "maximum_required_glibc": ".".join(map(str, max(glibc))) if glibc else None,
        "engine_sources": lock,
        "components": {str(path.relative_to(ROOT)): sha256(path) for path in required},
        "runtime_validation": "Version command only. VPN connections and target-host provisioning are not tested by this build.",
    }
    (out / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    entries = [f"{sha256(path)}  {path.name}\n" for path in sorted(out.iterdir()) if path.is_file()]
    (out / "SHA256SUMS").write_text("".join(entries))
    print(f"Prepared {asset}, SHA256SUMS, build-manifest.json, install.sh and LICENSE")


if __name__ == "__main__":
    main()
