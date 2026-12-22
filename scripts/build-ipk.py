#!/usr/bin/env python3
"""Build the luci-app-drcom-duallink OpenWrt package (IPK, 24.10 tar.gz form).

No OpenWrt SDK is required: the resulting outer archive contains
debian-binary, control.tar.gz and data.tar.gz, matching scripts/ipkg-build in
OpenWrt 24.10. All timestamps are pinned so repeated builds are reproducible.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import os
import shlex
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES_DIR = ROOT / "files"

PKG_NAME = "luci-app-drcom-duallink"
PKG_VERSION = "1.0.3"
PKG_RELEASE = "1"
PKG_ARCH = "all"
PKG_MAINTAINER = "chiyannengnai <155827440+chiyannengnai@users.noreply.github.com>"
PKG_SOURCE = "https://github.com/chiyannengnai/openwrt-drcom-only-duallink"
# 2026-12-22 00:00:00 UTC. Can be overridden with SOURCE_DATE_EPOCH.
DEFAULT_SOURCE_DATE_EPOCH = 1797897600

MODE_MAP = {
    "etc/drcom.sh": 0o755,
    "etc/init.d/drcom": 0o755,
    "etc/config/drcom": 0o600,
}

CONFFILES = ["/etc/config/drcom"]

DEPENDS = "luci-base, luci-compat, rpcd-mod-luci, curl, ca-bundle, firewall4, uci"

CREDENTIAL_FIELDS = ("username", "password", "wifi_username", "wifi_password")


def normalize_mode(path: Path) -> int:
    rel = path.relative_to(FILES_DIR).as_posix()
    if rel in MODE_MAP:
        return MODE_MAP[rel]
    return 0o644


def make_tar_info(name: str, mode: int, size: int, epoch: int, is_dir: bool) -> tarfile.TarInfo:
    ti = tarfile.TarInfo(name)
    ti.mode = mode
    ti.uid = 0
    ti.gid = 0
    ti.uname = ""
    ti.gname = ""
    ti.mtime = epoch
    ti.size = size
    if is_dir:
        ti.type = tarfile.DIRTYPE
        ti.size = 0
    else:
        ti.type = tarfile.REGTYPE
    return ti


def build_data_tar(epoch: int) -> bytes:
    """Return uncompressed data tar containing ./ etc; collect files sorted."""
    files: list[tuple[str, Path, bool]] = [(".", FILES_DIR, True)]
    for path in sorted(FILES_DIR.rglob("*"), key=lambda p: p.relative_to(FILES_DIR).as_posix()):
        rel = path.relative_to(FILES_DIR).as_posix()
        files.append(("./" + rel, path, path.is_dir()))

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name, path, is_dir in files:
            mode = 0o755 if is_dir else normalize_mode(path)
            ti = make_tar_info(name, mode, 0, epoch, is_dir)
            if is_dir:
                tf.addfile(ti)
            else:
                data = path.read_bytes()
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def make_tar_gz_from_entries(entries: list[tuple[str, bytes, int]], epoch: int) -> bytes:
    """entries: (archive-name, content, mode); returns gzip-compressed tar."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name, content, mode in entries:
            ti = make_tar_info(name, mode, len(content), epoch, False)
            tf.addfile(ti, io.BytesIO(content))
    return gzip.compress(buf.getvalue(), compresslevel=9, mtime=0)


def build_control_tar(epoch: int, installed_size: int) -> bytes:
    control = f"""Package: {PKG_NAME}
Version: {PKG_VERSION}-{PKG_RELEASE}
Depends: {DEPENDS}
Source: {PKG_SOURCE}
SourceName: {PKG_NAME}
License: MIT
Maintainer: {PKG_MAINTAINER}
Section: luci
SourceDateEpoch: {epoch}
Architecture: {PKG_ARCH}
Installed-Size: {installed_size}
Description: Dr.COM-only dual-link campus guard with LuCI.
 Weighted per-connection balancing across wired and 5G STA campus links,
 independent Dr.COM logins, USB CPE fallback and traffic statistics.
"""
    postinst = (
        "#!/bin/sh\n"
        "[ -n \"${IPKG_INSTROOT:-}\" ] && exit 0\n"
        "[ -x /etc/init.d/drcom ] && /etc/init.d/drcom enable\n"
        "[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1\n"
        "rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null\n"
        "exit 0\n"
    )
    prerm = (
        "#!/bin/sh\n"
        "[ -n \"${IPKG_INSTROOT:-}\" ] && exit 0\n"
        "[ -x /etc/init.d/drcom ] && /etc/init.d/drcom stop 2>/dev/null\n"
        "exit 0\n"
    )
    entries = [
        ("./control", control.encode("utf-8"), 0o644),
        ("./conffiles", ("\n".join(CONFFILES) + "\n").encode("utf-8"), 0o644),
        ("./postinst", postinst.encode("utf-8"), 0o755),
        ("./prerm", prerm.encode("utf-8"), 0o755),
    ]
    return make_tar_gz_from_entries(entries, epoch)


def make_outer_tar_gz(debian_binary: bytes, control_gz: bytes, data_gz: bytes, epoch: int) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name, content in [
            ("./debian-binary", debian_binary),
            ("./data.tar.gz", data_gz),
            ("./control.tar.gz", control_gz),
        ]:
            ti = make_tar_info(name, 0o644, len(content), epoch, False)
            tf.addfile(ti, io.BytesIO(content))
    return gzip.compress(buf.getvalue(), compresslevel=9, mtime=0)


def credential_errors(cfg: str) -> list[str]:
    """Return every non-empty credential option or unparsable config line.

    UCI accepts single-quoted, double-quoted, and unquoted values, plus
    arbitrary indentation; a single-quote-only regex is not a safe check.
    Parse each line with shell-like tokenisation and fail closed if a line
    cannot be parsed or a credential field has a non-empty value.  Never
    include a credential value in the error message.
    """
    errors: list[str] = []
    for lineno, line in enumerate(cfg.splitlines(), 1):
        try:
            tokens = shlex.split(line, comments=True, posix=True)
        except ValueError:
            errors.append(f"line {lineno}: cannot parse UCI config line")
            continue
        if len(tokens) >= 2 and tokens[0] in ("option", "list") and tokens[1] in CREDENTIAL_FIELDS:
            if any(value != "" for value in tokens[2:]):
                errors.append(f"line {lineno}: non-empty {tokens[1]} (value hidden)")
    return errors


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out-dir", default=str(ROOT / "dist"))
    ap.add_argument("--version", action="store_true", help="print package version and exit")
    ns = ap.parse_args()
    if ns.version:
        print(f"{PKG_NAME} {PKG_VERSION}-{PKG_RELEASE}")
        return 0

    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", DEFAULT_SOURCE_DATE_EPOCH))

    # Fail closed if someone accidentally put credentials back into the source template.
    cfg = (FILES_DIR / "etc/config/drcom").read_text(encoding="utf-8")
    error_list = credential_errors(cfg)
    if error_list:
        for message in error_list:
            print(f"ERROR: files/etc/config/drcom: {message}; refusing to build", file=sys.stderr)
        return 1

    data_tar = build_data_tar(epoch)
    installed_size = len(data_tar)
    data_gz = gzip.compress(data_tar, compresslevel=9, mtime=0)
    control_gz = build_control_tar(epoch, installed_size)
    debian_binary = b"2.0\n"
    outer = make_outer_tar_gz(debian_binary, control_gz, data_gz, epoch)

    out_dir = Path(ns.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    filename = f"{PKG_NAME}_{PKG_VERSION}-{PKG_RELEASE}_{PKG_ARCH}.ipk"
    out_path = out_dir / filename
    out_path.write_bytes(outer)

    sha = hashlib.sha256(outer).hexdigest()
    (out_dir / (filename + ".sha256")).write_text(f"{sha}  {filename}\n", encoding="utf-8")

    print(f"Built: {out_path}")
    print(f"Size: {len(outer)} bytes")
    print(f"SHA256: {sha}")
    print(f"Data tar uncompressed size: {installed_size} bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
