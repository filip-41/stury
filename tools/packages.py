#!/usr/bin/env python3
"""Distribution manifests generated from release archives (`release.yml`).

Expected archive naming:
  stury-<VERSION>-<macos|linux|windows>-<x86_64|aarch64>[-musl].<tar.gz|zip>
each accompanied by a `<archive>.sha256` sidecar.

Subcommands:
  python3 tools/packages.py formula DIST        Print the Homebrew formula (Formula/stury.rb).
  python3 tools/packages.py nfpm DIST OUT       Stage files and write nFPM configs (.deb, .rpm, .apk) into OUT.
  python3 tools/packages.py pkgbuild DIST OUT   Write Arch Linux AUR PKGBUILD and .SRCINFO into OUT.
  python3 tools/packages.py scoop DIST          Print the Windows Scoop manifest (stury.json).
  python3 tools/packages.py winget DIST OUT     Write Windows winget 1.6.0 manifests into OUT.
  python3 tools/packages.py cli-wheels DIST OUT Package native stury-cli PEP 427 binary wheels (.whl + .sha256) into OUT.
"""

from __future__ import annotations

import base64
import csv
import hashlib
import io
import json
import os
import re
import stat
import struct
import sys
import tarfile
import zipfile

REPOSITORY = "filip-41/stury"
PUBLISHER = "filip-41"
MAINTAINER = "Filip Szewczyk <filip-41@users.noreply.github.com>"
WINGET_ID = "filip-41.stury"
WINGET_SCHEMA_VERSION = "1.6.0"
# Homebrew refuses descriptions opening with an article or exceeding 80 characters.
DESC = "Query, schema, and lossless edit tool for 30 formats (sq, jq, SQL, JSONPath)"
ARCHIVE_RE = re.compile(
    r"stury-(\d+\.\d+\.\d+(?:-[A-Za-z0-9.]+)?)-(macos|linux|windows)-(x86_64|aarch64)(?:-(musl))?\.(tar\.gz|zip)"
)
NFPM_ARCH = {"x86_64": "amd64", "aarch64": "arm64"}
# The release Homebrew names each macOS major by, for `depends_on macos:`.
# Apple moved from macOS 15 (sequoia) to year-based numbering at 26 (tahoe).
MACOS_NAMES = {
    11: "big_sur",
    12: "monterey",
    13: "ventura",
    14: "sonoma",
    15: "sequoia",
    26: "tahoe",
}
LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
PT_INTERP = 3


def _sha256_file(path: str) -> str:
    """Return the lowercase hex SHA-256 digest of a file using chunked reads."""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()


def read_archive(path: str) -> dict[str, bytes]:
    """Read archive entries keyed by path relative to the top-level directory."""
    files: dict[str, bytes] = {}
    if path.endswith(".zip"):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if not info.is_dir():
                    rel = info.filename.split("/", 1)[1] if "/" in info.filename else info.filename
                    files[rel] = z.read(info)
    else:
        with tarfile.open(path) as t:
            for member in t.getmembers():
                if member.isfile():
                    rel = member.name.split("/", 1)[1] if "/" in member.name else member.name
                    extracted = t.extractfile(member)
                    if extracted is not None:
                        files[rel] = extracted.read()
    return files


class Archive:
    """Verified release archive and its parsed platform metadata."""

    def __init__(self, path: str) -> None:
        m = ARCHIVE_RE.fullmatch(os.path.basename(path))
        if not m:
            raise ValueError(f"{path} is not a recognized release archive")
        self.path = path
        self.version = m.group(1)
        self.os = m.group(2)
        self.arch = m.group(3)
        self.libc = m.group(4) or ""
        if self.libc and self.os != "linux":
            raise ValueError(f"{path} uses -{self.libc} on non-linux OS {self.os}")

        sha_path = path + ".sha256"
        if not os.path.isfile(sha_path):
            raise ValueError(f"missing checksum sidecar {sha_path}")
        with open(sha_path, encoding="utf-8") as f:
            tokens = f.read().split()
        if not tokens:
            raise ValueError(f"{sha_path} is empty")
        digest = tokens[0].lower()
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise ValueError(f"{sha_path} has invalid sha256 {digest!r}")

        actual = _sha256_file(path)
        if actual != digest:
            raise ValueError(
                f"SHA-256 mismatch for {path}: sidecar={digest}, actual={actual}"
            )
        self.sha256 = digest
        self._files: dict[str, bytes] | None = None

    @property
    def files(self) -> dict[str, bytes]:
        if self._files is None:
            self._files = read_archive(self.path)
        return self._files

    @property
    def is_musl(self) -> bool:
        return self.libc == "musl"

    @property
    def target(self) -> str:
        suffix = f"-{self.libc}" if self.libc else ""
        return f"{self.os}-{self.arch}{suffix}"

    @property
    def stem(self) -> str:
        return f"stury-{self.version}-{self.target}"

    @property
    def binary(self) -> str:
        return "stury.exe" if self.os == "windows" else "stury"

    def url(self) -> str:
        return (
            f"https://github.com/{REPOSITORY}/releases/download/"
            f"v{self.version}/{os.path.basename(self.path)}"
        )


def load_archives(dist_dir: str) -> list[Archive]:
    found: list[Archive] = []
    for name in sorted(os.listdir(dist_dir)):
        if ARCHIVE_RE.fullmatch(name):
            found.append(Archive(os.path.join(dist_dir, name)))
    if not found:
        raise SystemExit(f"no release archives found in {dist_dir}")
    versions = {a.version for a in found}
    if len(versions) != 1:
        raise SystemExit(f"mixed versions in {dist_dir}: {sorted(versions)}")
    return found


def macos_floor(binary: bytes) -> tuple[int, int]:
    """Return the `(major, minor)` minimum macOS version from a 64-bit Mach-O `LC_BUILD_VERSION` or `LC_VERSION_MIN_MACOSX`."""
    if len(binary) < 32:
        raise ValueError("not a 64-bit little-endian Mach-O binary")
    magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", binary)
    if magic != 0xFEEDFACF:
        raise ValueError("not a 64-bit little-endian Mach-O binary")
    fallback: tuple[int, int] | None = None
    at = 32
    for _ in range(ncmds):
        if at + 8 > len(binary):
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", binary, at)
        if size < 8 or at + size > len(binary):
            raise ValueError("invalid Mach-O load command size")
        if cmd == LC_BUILD_VERSION and size >= 16:
            minos = struct.unpack_from("<I", binary, at + 12)[0]
            return minos >> 16, (minos >> 8) & 0xFF
        if cmd == LC_VERSION_MIN_MACOSX and size >= 12 and fallback is None:
            ver = struct.unpack_from("<I", binary, at + 8)[0]
            fallback = (ver >> 16, (ver >> 8) & 0xFF)
        at += size
    if fallback is not None:
        return fallback
    raise ValueError("the binary names no LC_BUILD_VERSION or LC_VERSION_MIN_MACOSX")


def macos_formula_name(major: int) -> str:
    """Map a Mach-O macOS major version to its Homebrew `depends_on macos:` symbol name."""
    name = MACOS_NAMES.get(major)
    if name is not None:
        return name
    if major in (27, 28):
        # Fall back to the newest assigned Homebrew symbol until Homebrew names macOS 27/28.
        return MACOS_NAMES[26]
    raise SystemExit(
        f"no Homebrew name for macOS {major}; add it to MACOS_NAMES in tools/packages.py"
    )


def glibc_floor(binary: bytes) -> tuple[int, int]:
    """Return the newest `(major, minor)` GLIBC symbol version referenced by an ELF binary."""
    versions = {
        tuple(map(int, v.split(b".")))
        for v in re.findall(rb"GLIBC_(\d+\.\d+)(?![.\d])", binary)
    }
    if not versions:
        raise ValueError("the binary takes no versioned glibc symbol")
    maj, minor = max(versions)
    return maj, minor


def validate_musl_elf(binary: bytes) -> None:
    """Verify a Linux musl binary is a static ELF executable without glibc symbols or PT_INTERP."""
    if not binary.startswith(b"\x7fELF"):
        raise ValueError("not an ELF binary")
    if re.search(rb"GLIBC_\d+\.\d+(?![.\d])", binary):
        raise ValueError("musl binary unexpectedly references versioned glibc symbols")
    if len(binary) >= 64 and binary[4] == 2 and binary[5] in (1, 2):
        endian = "<" if binary[5] == 1 else ">"
        e_phoff = struct.unpack_from(f"{endian}Q", binary, 32)[0]
        e_phentsize, e_phnum = struct.unpack_from(f"{endian}HH", binary, 54)
        if e_phnum > 0:
            if e_phentsize < 4 or e_phoff + e_phnum * e_phentsize > len(binary):
                raise ValueError("truncated ELF64 program header table")
            for i in range(e_phnum):
                p_type = struct.unpack_from(f"{endian}I", binary, e_phoff + i * e_phentsize)[0]
                if p_type == PT_INTERP:
                    raise ValueError("musl binary has PT_INTERP (dynamically linked)")


def render_formula(found: list[Archive]) -> str:
    by = {(a.os, a.arch): a for a in found if not a.is_musl}
    missing = [
        f"{o}-{c}"
        for o in ("macos", "linux")
        for c in ("aarch64", "x86_64")
        if (o, c) not in by
    ]
    if missing:
        raise SystemExit(f"formula needs archives for: {', '.join(missing)}")

    macos_floors: list[int] = []
    for c in ("aarch64", "x86_64"):
        try:
            bin_bytes = by[("macos", c)].files.get("stury")
        except (tarfile.TarError, zipfile.BadZipFile, OSError):
            bin_bytes = None
        if bin_bytes:
            try:
                macos_floors.append(macos_floor(bin_bytes)[0])
            except ValueError:
                pass
    floor_line = (
        f"    depends_on macos: :{macos_formula_name(max(macos_floors))}\n"
        if macos_floors
        else ""
    )

    def source(o: str, c: str, indent: int) -> str:
        a = by[(o, c)]
        pad = " " * indent
        return f'{pad}url "{a.url()}"\n{pad}sha256 "{a.sha256}"\n'

    version = found[0].version
    return (
        "class Stury < Formula\n"
        f'  desc "{DESC}"\n'
        f'  homepage "https://github.com/{REPOSITORY}"\n'
        f'  version "{version}"\n'
        '  license "MIT"\n'
        "\n"
        "  on_macos do\n"
        f"{floor_line}"
        "    on_arm do\n" + source("macos", "aarch64", 6) + "    end\n"
        "    on_intel do\n" + source("macos", "x86_64", 6) + "    end\n"
        "  end\n"
        "\n"
        "  on_linux do\n"
        "    on_arm do\n" + source("linux", "aarch64", 6) + "    end\n"
        "    on_intel do\n" + source("linux", "x86_64", 6) + "    end\n"
        "  end\n"
        "\n"
        "  def install\n"
        '    bin.install "stury"\n'
        '    man1.install "docs/stury.1"\n'
        '    include.install "capi/stury.h" if File.exist?("capi/stury.h")\n'
        '    lib.install Dir["capi/libstury_c.*"] if Dir.exist?("capi")\n'
        '    prefix.install "LICENSE", "THIRD_PARTY_NOTICES.md"\n'
        "  end\n"
        "\n"
        "  test do\n"
        '    assert_match "stury #{version}", shell_output("#{bin}/stury --version").strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury \'.a\'", \'{"a":2}\').strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury --sq \'input.a\'", \'{"a":2}\').strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury --jq \'.a\'", \'{"a":2}\').strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury --jsonpath \'$.a\'", \'{"a":2}\').strip\n'
        "  end\n"
        "end\n"
    )


def _yaml_quote(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def _stage_linux_files(a: Archive, stage_dir: str) -> None:
    """Write the binary, man page, and license files from a Linux archive into `stage_dir`."""
    required = [
        ("stury", 0o755),
        ("docs/stury.1", 0o644),
        ("LICENSE", 0o644),
        ("THIRD_PARTY_NOTICES.md", 0o644),
    ]
    for rel, mode in required:
        if rel not in a.files:
            raise ValueError(f"archive {a.path} is missing required file {rel}")
        dst = os.path.join(stage_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "wb") as f:
            f.write(a.files[rel])
        os.chmod(dst, mode)


def render_nfpm_config(a: Archive, packager: str, stage_dir: str) -> str:
    """Render a deterministic nFPM YAML configuration for `packager` (`deb`, `rpm`, or `apk`)."""
    if packager not in ("deb", "rpm", "apk"):
        raise ValueError(f"unsupported nfpm packager: {packager}")
    nfpm_arch = NFPM_ARCH[a.arch]
    stage_posix = stage_dir.replace(os.sep, "/")
    release = "0" if packager == "apk" else "1"
    lines = [
        'name: "stury"',
        f"arch: {_yaml_quote(nfpm_arch)}",
        'platform: "linux"',
        f"version: {_yaml_quote(a.version)}",
        f"release: {_yaml_quote(release)}",
        'section: "utils"',
        'priority: "optional"',
        f"maintainer: {_yaml_quote(MAINTAINER)}",
        f"description: {_yaml_quote(DESC)}",
        f"vendor: {_yaml_quote(PUBLISHER)}",
        f"homepage: {_yaml_quote(f'https://github.com/{REPOSITORY}')}",
        'license: "MIT"',
    ]
    if packager == "apk":
        validate_musl_elf(a.files["stury"])
        lines.append("depends: []")
    else:
        major, minor = glibc_floor(a.files["stury"])
        dep = f"libc6 (>= {major}.{minor})" if packager == "deb" else f"glibc >= {major}.{minor}"
        lines.extend(["depends:", f"  - {_yaml_quote(dep)}"])
    lines.extend(
        [
            "contents:",
            f"  - src: {_yaml_quote(f'{stage_posix}/stury')}",
            '    dst: "/usr/bin/stury"',
            "    file_info:",
            "      mode: 0755",
            "      owner: root",
            "      group: root",
            f"  - src: {_yaml_quote(f'{stage_posix}/docs/stury.1')}",
            '    dst: "/usr/share/man/man1/stury.1"',
            "    file_info:",
            "      mode: 0644",
            "      owner: root",
            "      group: root",
            f"  - src: {_yaml_quote(f'{stage_posix}/LICENSE')}",
            '    dst: "/usr/share/licenses/stury/LICENSE"',
            "    file_info:",
            "      mode: 0644",
            "      owner: root",
            "      group: root",
            f"  - src: {_yaml_quote(f'{stage_posix}/THIRD_PARTY_NOTICES.md')}",
            '    dst: "/usr/share/licenses/stury/THIRD_PARTY_NOTICES.md"',
            "    file_info:",
            "      mode: 0644",
            "      owner: root",
            "      group: root",
        ]
    )
    return "\n".join(lines) + "\n"


def write_nfpm(found: list[Archive], out: str) -> list[str]:
    """Stage Linux archives and write deterministic nFPM YAML configs for deb, rpm, and apk."""
    glibc = {a.arch: a for a in found if a.os == "linux" and not a.is_musl}
    musl = {a.arch: a for a in found if a.os == "linux" and a.is_musl}
    missing = [f"linux-{c}" for c in ("x86_64", "aarch64") if c not in glibc]
    missing.extend(f"linux-{c}-musl" for c in ("x86_64", "aarch64") if c not in musl)
    if missing:
        raise SystemExit(f"nfpm packaging needs archives for: {', '.join(missing)}")

    os.makedirs(out, exist_ok=True)
    written: list[str] = []
    for arch in ("x86_64", "aarch64"):
        nfpm_arch = NFPM_ARCH[arch]
        glibc_stage = os.path.abspath(os.path.join(out, "stage", f"linux-{arch}"))
        _stage_linux_files(glibc[arch], glibc_stage)
        for packager in ("deb", "rpm"):
            cfg_path = os.path.join(out, f"nfpm-{packager}-{nfpm_arch}.yaml")
            with open(cfg_path, "w", encoding="utf-8", newline="\n") as f:
                f.write(render_nfpm_config(glibc[arch], packager, glibc_stage))
            written.append(cfg_path)

        musl_stage = os.path.abspath(os.path.join(out, "stage", f"linux-{arch}-musl"))
        _stage_linux_files(musl[arch], musl_stage)
        cfg_path = os.path.join(out, f"nfpm-apk-{nfpm_arch}.yaml")
        with open(cfg_path, "w", encoding="utf-8", newline="\n") as f:
            f.write(render_nfpm_config(musl[arch], "apk", musl_stage))
        written.append(cfg_path)
    return written


def _arch_pkgver(version: str) -> str:
    """Convert a SemVer string to a valid Arch Linux PKGBUILD `pkgver` (forbids `-`)."""
    pkgver = version.replace("-", "_")
    if not re.fullmatch(r"[A-Za-z0-9._+]+", pkgver):
        raise ValueError(f"invalid Arch pkgver derived from {version!r}")
    return pkgver


def render_pkgbuild(found: list[Archive]) -> tuple[str, str]:
    linux = {a.arch: a for a in found if a.os == "linux" and not a.is_musl}
    missing = [f"linux-{c}" for c in ("x86_64", "aarch64") if c not in linux]
    if missing:
        raise SystemExit(f"PKGBUILD needs archives for: {', '.join(missing)}")
    x86 = linux["x86_64"]
    arm = linux["aarch64"]
    version = x86.version
    pkgver = _arch_pkgver(version)
    ver_var = "_pkgver" if pkgver != version else "pkgver"
    upstream_line = f"_pkgver={version}\n" if pkgver != version else ""

    pkgbuild = (
        f"# Maintainer: {MAINTAINER}\n"
        "pkgname=stury-bin\n"
        f"{upstream_line}"
        f"pkgver={pkgver}\n"
        "pkgrel=1\n"
        f'pkgdesc="{DESC}"\n'
        "arch=('x86_64' 'aarch64')\n"
        f'url="https://github.com/{REPOSITORY}"\n'
        "license=('MIT')\n"
        "provides=('stury')\n"
        "conflicts=('stury')\n"
        f'source_x86_64=("stury-${{{ver_var}}}-linux-x86_64.tar.gz::https://github.com/{REPOSITORY}/releases/download/v${{{ver_var}}}/stury-${{{ver_var}}}-linux-x86_64.tar.gz")\n'
        f'source_aarch64=("stury-${{{ver_var}}}-linux-aarch64.tar.gz::https://github.com/{REPOSITORY}/releases/download/v${{{ver_var}}}/stury-${{{ver_var}}}-linux-aarch64.tar.gz")\n'
        f"sha256sums_x86_64=('{x86.sha256}')\n"
        f"sha256sums_aarch64=('{arm.sha256}')\n"
        "\n"
        "package() {\n"
        f'  local _dir="${{srcdir}}/stury-${{{ver_var}}}-linux-${{CARCH}}"\n'
        '  install -Dm755 "${_dir}/stury" "${pkgdir}/usr/bin/stury"\n'
        '  install -Dm644 "${_dir}/docs/stury.1" "${pkgdir}/usr/share/man/man1/stury.1"\n'
        '  install -Dm644 "${_dir}/LICENSE" "${pkgdir}/usr/share/licenses/${pkgname}/LICENSE"\n'
        '  install -Dm644 "${_dir}/THIRD_PARTY_NOTICES.md" "${pkgdir}/usr/share/licenses/${pkgname}/THIRD_PARTY_NOTICES.md"\n'
        "}\n"
    )
    srcinfo = (
        "pkgbase = stury-bin\n"
        f"\tpkgdesc = {DESC}\n"
        f"\tpkgver = {pkgver}\n"
        "\tpkgrel = 1\n"
        f"\turl = https://github.com/{REPOSITORY}\n"
        "\tarch = x86_64\n"
        "\tarch = aarch64\n"
        "\tlicense = MIT\n"
        "\tprovides = stury\n"
        "\tconflicts = stury\n"
        f"\tsource_x86_64 = stury-{version}-linux-x86_64.tar.gz::{x86.url()}\n"
        f"\tsha256sums_x86_64 = {x86.sha256}\n"
        f"\tsource_aarch64 = stury-{version}-linux-aarch64.tar.gz::{arm.url()}\n"
        f"\tsha256sums_aarch64 = {arm.sha256}\n"
        "\n"
        "pkgname = stury-bin\n"
    )
    return pkgbuild, srcinfo


def render_scoop(found: list[Archive]) -> str:
    win = next((a for a in found if a.os == "windows" and a.arch == "x86_64"), None)
    if win is None:
        raise SystemExit("Scoop manifest needs archive for windows-x86_64")
    payload = {
        "version": win.version,
        "description": DESC,
        "homepage": f"https://github.com/{REPOSITORY}",
        "license": "MIT",
        "architecture": {
            "64bit": {
                "url": win.url(),
                "hash": win.sha256,
                "extract_dir": win.stem,
            }
        },
        "bin": "stury.exe",
        "checkver": "github",
        "autoupdate": {
            "architecture": {
                "64bit": {
                    "url": f"https://github.com/{REPOSITORY}/releases/download/v$version/stury-$version-windows-x86_64.zip",
                    "extract_dir": "stury-$version-windows-x86_64",
                    "hash": {"url": "$url.sha256"},
                }
            }
        },
    }
    return json.dumps(payload, indent=2) + "\n"


def render_winget(found: list[Archive]) -> dict[str, str]:
    win = next((a for a in found if a.os == "windows" and a.arch == "x86_64"), None)
    if win is None:
        raise SystemExit("winget manifests need archive for windows-x86_64")
    v = win.version
    sv = WINGET_SCHEMA_VERSION
    return {
        f"{WINGET_ID}.yaml": (
            f"# yaml-language-server: $schema=https://aka.ms/winget-manifest.version.{sv}.schema.json\n"
            f"PackageIdentifier: {WINGET_ID}\n"
            f"PackageVersion: {v}\n"
            "DefaultLocale: en-US\n"
            "ManifestType: version\n"
            f"ManifestVersion: {sv}\n"
        ),
        f"{WINGET_ID}.installer.yaml": (
            f"# yaml-language-server: $schema=https://aka.ms/winget-manifest.installer.{sv}.schema.json\n"
            f"PackageIdentifier: {WINGET_ID}\n"
            f"PackageVersion: {v}\n"
            "InstallerType: zip\n"
            "NestedInstallerType: portable\n"
            "NestedInstallerFiles:\n"
            f"  - RelativeFilePath: {win.stem}\\stury.exe\n"
            "    PortableCommandAlias: stury\n"
            "Installers:\n"
            "  - Architecture: x64\n"
            f"    InstallerUrl: {win.url()}\n"
            f"    InstallerSha256: {win.sha256.upper()}\n"
            "ManifestType: installer\n"
            f"ManifestVersion: {sv}\n"
        ),
        f"{WINGET_ID}.locale.en-US.yaml": (
            f"# yaml-language-server: $schema=https://aka.ms/winget-manifest.defaultLocale.{sv}.schema.json\n"
            f"PackageIdentifier: {WINGET_ID}\n"
            f"PackageVersion: {v}\n"
            "PackageLocale: en-US\n"
            f"Publisher: {PUBLISHER}\n"
            f"PublisherUrl: https://github.com/{PUBLISHER}\n"
            f"PublisherSupportUrl: https://github.com/{REPOSITORY}/issues\n"
            "PackageName: stury\n"
            f"PackageUrl: https://github.com/{REPOSITORY}\n"
            "License: MIT\n"
            f"LicenseUrl: https://github.com/{REPOSITORY}/blob/v{v}/LICENSE\n"
            f"ShortDescription: {DESC}\n"
            "Moniker: stury\n"
            "Tags:\n"
            "  - cli\n"
            "  - csv\n"
            "  - jq\n"
            "  - json\n"
            "  - jsonpath\n"
            "  - parquet\n"
            "  - sql\n"
            "  - toml\n"
            "  - xml\n"
            "  - yaml\n"
            f"ReleaseNotesUrl: https://github.com/{REPOSITORY}/releases/tag/v{v}\n"
            "ManifestType: defaultLocale\n"
            f"ManifestVersion: {sv}\n"
        ),
    }


def _pep440_version(version: str) -> str:
    """Convert a Cargo semver string (e.g. `0.7.0` or `0.7.0-rc.1`) to PEP 440."""
    m = re.fullmatch(r"(\d+\.\d+\.\d+)(?:-(alpha|beta|rc)\.?(\d+))?", version)
    if m:
        base, pre, num = m.groups()
        if pre is None:
            return base
        tag = {"alpha": "a", "beta": "b", "rc": "rc"}[pre]
        return f"{base}{tag}{num}"
    return version.replace("-", ".")


def _wheel_record_hash(data: bytes) -> str:
    digest = hashlib.sha256(data).digest()
    return "sha256=" + base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")


def _wheel_zipinfo(path: str, mode: int) -> zipfile.ZipInfo:
    zi = zipfile.ZipInfo(path, date_time=(2026, 1, 1, 0, 0, 0))
    zi.compress_type = zipfile.ZIP_DEFLATED
    zi.create_system = 3  # Unix permissions respected by pip/uv/pipx
    zi.external_attr = (stat.S_IFREG | mode) << 16
    return zi


def _cli_wheel_platform_tag(a: Archive) -> str:
    """Return the PEP 427 platform tag (compressed if multi-tag) for a release archive."""
    binary = a.files.get(a.binary)
    if binary is None:
        raise ValueError(f"archive {a.path} is missing required binary {a.binary}")
    if a.os == "linux" and a.is_musl:
        validate_musl_elf(binary)
        if a.arch == "x86_64":
            return "manylinux_2_17_x86_64.musllinux_1_1_x86_64"
        if a.arch == "aarch64":
            return "manylinux_2_17_aarch64.musllinux_1_1_aarch64"
    elif a.os == "macos":
        major, minor = macos_floor(binary)
        mac_arch = "arm64" if a.arch == "aarch64" else "x86_64"
        return f"macosx_{major}_{minor}_{mac_arch}"
    elif a.os == "windows" and a.arch == "x86_64":
        return "win_amd64"
    raise ValueError(f"unsupported cli-wheel target {a.target}")


def write_cli_wheels(found: list[Archive], out: str) -> list[str]:
    """Package prebuilt PGO binaries into 5 zero-dependency PEP 427 `stury-cli` wheels + `.sha256`."""
    by_target = {a.target: a for a in found}
    required_targets = (
        "linux-x86_64-musl",
        "linux-aarch64-musl",
        "macos-aarch64",
        "macos-x86_64",
        "windows-x86_64",
    )
    missing = [t for t in required_targets if t not in by_target]
    if missing:
        raise SystemExit(f"cli-wheels packaging needs archives for: {', '.join(missing)}")

    os.makedirs(out, exist_ok=True)
    written: list[str] = []
    for target in required_targets:
        a = by_target[target]
        ver = _pep440_version(a.version)
        plat_tag = _cli_wheel_platform_tag(a)
        binary = a.files[a.binary]
        if "LICENSE" not in a.files:
            raise ValueError(f"archive {a.path} is missing required file LICENSE")

        dist_info = f"stury_cli-{ver}.dist-info"
        data_dir = f"stury_cli-{ver}.data"
        whl_name = f"stury_cli-{ver}-py3-none-{plat_tag}.whl"
        whl_path = os.path.join(out, whl_name)

        readme = a.files.get("README.md")
        long_desc = (
            readme.decode("utf-8", errors="replace").strip()
            if readme is not None
            else f"# stury-cli\n\n{DESC}.\n\nSee https://github.com/{REPOSITORY}.\n"
        )
        metadata_lines = [
            "Metadata-Version: 2.1",
            "Name: stury-cli",
            f"Version: {ver}",
            f"Summary: {DESC}",
            f"Home-page: https://github.com/{REPOSITORY}",
            f"Project-URL: Repository, https://github.com/{REPOSITORY}",
            f"Project-URL: Changelog, https://github.com/{REPOSITORY}/blob/main/CHANGELOG.md",
            f"Author-email: {MAINTAINER}",
            "License: MIT",
            "Requires-Python: >=3.8",
            "Description-Content-Type: text/markdown",
            "",
            long_desc,
            "",
        ]
        metadata_bytes = "\n".join(metadata_lines).encode("utf-8")

        wheel_lines = [
            "Wheel-Version: 1.0",
            "Generator: stury-packages",
            "Root-Is-Purelib: false",
            *[f"Tag: py3-none-{t}" for t in plat_tag.split(".")],
            "",
        ]
        wheel_bytes = "\n".join(wheel_lines).encode("utf-8")

        entries: list[tuple[str, bytes, int]] = [
            (f"{data_dir}/scripts/{a.binary}", binary, 0o755),
            (f"{dist_info}/LICENSE", a.files["LICENSE"], 0o644),
        ]
        if "THIRD_PARTY_NOTICES.md" in a.files:
            entries.append(
                (f"{dist_info}/THIRD_PARTY_NOTICES.md", a.files["THIRD_PARTY_NOTICES.md"], 0o644)
            )
        entries.extend(
            [
                (f"{dist_info}/METADATA", metadata_bytes, 0o644),
                (f"{dist_info}/WHEEL", wheel_bytes, 0o644),
            ]
        )

        rec_buf = io.StringIO()
        rec_writer = csv.writer(rec_buf, lineterminator="\n")
        for path, payload, _ in entries:
            rec_writer.writerow([path, _wheel_record_hash(payload), str(len(payload))])
        record_path = f"{dist_info}/RECORD"
        rec_writer.writerow([record_path, "", ""])
        record_bytes = rec_buf.getvalue().encode("utf-8")

        with zipfile.ZipFile(whl_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for path, payload, mode in entries:
                zf.writestr(_wheel_zipinfo(path, mode), payload)
            zf.writestr(_wheel_zipinfo(record_path, 0o644), record_bytes)

        with open(whl_path + ".sha256", "w", encoding="utf-8", newline="\n") as sf:
            sf.write(f"{_sha256_file(whl_path)}  {whl_name}\n")
        written.append(whl_path)
    return written


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[0] == "formula":
        sys.stdout.write(render_formula(load_archives(argv[1])))
        return 0
    if len(argv) == 3 and argv[0] == "nfpm":
        for path in write_nfpm(load_archives(argv[1]), argv[2]):
            print(path)
        return 0
    if len(argv) == 3 and argv[0] == "pkgbuild":
        pkgbuild, srcinfo = render_pkgbuild(load_archives(argv[1]))
        os.makedirs(argv[2], exist_ok=True)
        for name, body in (("PKGBUILD", pkgbuild), (".SRCINFO", srcinfo)):
            path = os.path.join(argv[2], name)
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(body)
            print(path)
        return 0
    if len(argv) == 2 and argv[0] == "scoop":
        sys.stdout.write(render_scoop(load_archives(argv[1])))
        return 0
    if len(argv) == 3 and argv[0] == "winget":
        manifests = render_winget(load_archives(argv[1]))
        os.makedirs(argv[2], exist_ok=True)
        for name, body in manifests.items():
            path = os.path.join(argv[2], name)
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(body)
            print(path)
        return 0
    if len(argv) == 3 and argv[0] == "cli-wheels":
        for path in write_cli_wheels(load_archives(argv[1]), argv[2]):
            print(path)
        return 0
    raise SystemExit(__doc__)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
