#!/usr/bin/env python3
"""Build a reproducible pure-Python wheel or source archive for zidl-cdr-python."""

from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import io
from pathlib import Path
import re
import sys
import tarfile
import zipfile

PACKAGE = Path(__file__).resolve().parent
SRC_DIR = PACKAGE / "src" / "zidl_cdr"


def _pep440_version(raw: str) -> str:
    """Convert a zidl build.zig.zon version string into a PEP 440 version."""
    m = re.match(r"^(\d+(?:\.\d+)*)(.*)$", raw.strip())
    if not m:
        raise ValueError(f"invalid version string: {raw!r}")
    base, suffix = m.group(1), m.group(2)
    if not suffix:
        return base
    # Preserve suffix as a PEP 440 local version identifier (e.g. 0.3.48+zig.0.17.1)
    cleaned = re.sub(r"[^0-9A-Za-z.]+", ".", suffix.lstrip("-+")).strip(".")
    return f"{base}+{cleaned}" if cleaned else base


def version_string() -> str:
    version_file = PACKAGE / "VERSION"
    if version_file.exists():
        return version_file.read_text(encoding="utf-8").strip()
    zon = (PACKAGE.parents[1] / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
    if not match:
        raise ValueError("version field not found in build.zig.zon")
    return match.group(1)


def api_level() -> int:
    init_text = (SRC_DIR / "__init__.py").read_text(encoding="utf-8")
    match = re.search(r"^API_LEVEL\s*=\s*(\d+)\s*$", init_text, re.MULTILINE)
    if not match:
        raise ValueError("API_LEVEL not found in zidl_cdr/__init__.py")
    return int(match.group(1))


def _license_bytes() -> bytes:
    local = PACKAGE / "LICENSE"
    if local.exists():
        return local.read_bytes()
    return (PACKAGE.parents[1] / "LICENSE").read_bytes()


def _record_line(name: str, data: bytes) -> str:
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
    return f"{name},sha256={digest},{len(data)}\n"


def make_wheel(output: Path, raw_version: str | None = None) -> Path:
    ver = _pep440_version(raw_version or version_string())
    api = api_level()
    dist_info = f"zidl_cdr-{ver}.dist-info"
    entries: dict[str, bytes] = {}

    for path in sorted(SRC_DIR.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts:
            rel = path.relative_to(PACKAGE / "src").as_posix()
            entries[rel] = path.read_bytes()

    metadata = (
        "Metadata-Version: 2.1\n"
        "Name: zidl-cdr\n"
        f"Version: {ver}\n"
        "Summary: Standalone pure-Python CDR/XCDR runtime for zidl-generated types\n"
        "Requires-Python: >=3.10\n"
        f"Description-Content-Type: text/markdown\n"
        f"X-Zidl-Cdr-Api-Level: {api}\n\n"
        + (PACKAGE / "README.md").read_text(encoding="utf-8")
    ).encode("utf-8")
    wheel_meta = (
        "Wheel-Version: 1.0\n"
        "Generator: zidl-cdr-python/build.py\n"
        "Root-Is-Purelib: true\n"
        "Tag: py3-none-any\n"
    ).encode("utf-8")

    entries[f"{dist_info}/METADATA"] = metadata
    entries[f"{dist_info}/WHEEL"] = wheel_meta
    entries[f"{dist_info}/LICENSE"] = _license_bytes()

    record_lines = [_record_line(name, entries[name]) for name in sorted(entries)]
    record_name = f"{dist_info}/RECORD"
    record_lines.append(f"{record_name},,\n")
    entries[record_name] = "".join(record_lines).encode("utf-8")

    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for name in sorted(entries):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(info, entries[name], compresslevel=9)
    return output


def make_source(output: Path, raw_version: str | None = None) -> Path:
    ver = _pep440_version(raw_version or version_string())
    files: dict[str, bytes] = {}
    for path in sorted(SRC_DIR.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts:
            files[path.relative_to(PACKAGE).as_posix()] = path.read_bytes()
    for name in ("README.md", "pyproject.toml", "build.py", "test.py"):
        p = PACKAGE / name
        if p.exists():
            files[name] = p.read_bytes()
    files["LICENSE"] = _license_bytes()
    files["VERSION"] = (ver + "\n").encode("ascii")

    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("wb") as raw, gzip.GzipFile(
        filename="", mode="wb", fileobj=raw, mtime=0
    ) as gz:
        with tarfile.open(fileobj=gz, mode="w") as tf:
            for name, data in sorted(files.items()):
                info = tarfile.TarInfo(f"zidl-cdr-python-{ver}/{name}")
                info.size = len(data)
                info.mode = 0o644
                tf.addfile(info, io.BytesIO(data))
    return output


def build_wheel(
    wheel_directory: str,
    config_settings: object = None,
    metadata_directory: object = None,
) -> str:
    """PEP 517 build_wheel hook."""
    del config_settings, metadata_directory
    ver = _pep440_version(version_string())
    filename = f"zidl_cdr-{ver}-py3-none-any.whl"
    make_wheel(Path(wheel_directory) / filename)
    return filename


def build_sdist(
    sdist_directory: str,
    config_settings: object = None,
) -> str:
    """PEP 517 build_sdist hook."""
    del config_settings
    ver = _pep440_version(version_string())
    filename = f"zidl_cdr-{ver}.tar.gz"
    make_source(Path(sdist_directory) / filename)
    return filename


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    w = sub.add_parser("wheel", help="Build a reproducible py3-none-any wheel")
    w.add_argument("--version", help="Override package version")
    w.add_argument("--output", required=True, type=Path)
    s = sub.add_parser("source", help="Build a reproducible source tarball")
    s.add_argument("--version", help="Override package version")
    s.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        if args.action == "wheel":
            make_wheel(args.output, args.version)
        else:
            make_source(args.output, args.version)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
