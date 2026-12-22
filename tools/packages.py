#!/usr/bin/env python3
"""The packages a published release goes out in, written from its archives (release.yml's stury-VERSION-OS-ARCH[-musl].tar.gz
and .zip, each beside its .sha256).

Subcommands:
  python3 tools/packages.py wheels DIST OUT     Write PyPI wheels (manylinux, musllinux, macosx, win_amd64) into OUT.
  python3 tools/packages.py formula DIST        Print the Homebrew formula for the darwin and linux glibc archives.
  python3 tools/packages.py nfpm DIST OUT       Stage files and write nFPM configs (.deb, .rpm, .apk) into OUT.
  python3 tools/packages.py pkgbuild DIST OUT   Write Arch Linux AUR PKGBUILD and .SRCINFO into OUT.
  python3 tools/packages.py scoop DIST          Print the Windows Scoop manifest (stury.json).
  python3 tools/packages.py winget DIST OUT     Write Windows winget 1.6.0 manifests into OUT.
"""

import base64
import hashlib
import json
import os
import re
import struct
import sys
import tarfile
import zipfile

REPOSITORY = "filip-41/stury"
PUBLISHER = "filip-41"
MAINTAINER = "Filip Szewczyk <filip-41@users.noreply.github.com>"
WINGET_ID = "filip-41.stury"
WINGET_SCHEMA_VERSION = "1.6.0"
SUMMARY = (
    "A fast multi-format query, conversion, schema, and lossless editing engine "
    "(jq, SQL, and JSONPath across 15+ formats including JSON, YAML, TOML, XML, HTML, CSV, CBOR, MessagePack, Arrow, Parquet, XLSX, and ODS)"
)
# Homebrew refuses a description that opens on an article or exceeds 80 characters.
DESC = "Query, schema, and lossless edit tool for 15+ formats (jq, SQL, JSONPath)"
ARCHIVE = re.compile(r"stury-(\d+\.\d+\.\d+)-(darwin|linux|windows)-(amd64|arm64)(?:-(musl))?\.(tar\.gz|zip)")
MACHINE = {"amd64": "x86_64", "arm64": "aarch64"}
MACOS_ARCH = {"amd64": "x86_64", "arm64": "arm64"}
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
LC_BUILD_VERSION = 0x32
# Every entry of a wheel takes one time, so the same archive writes the same wheel.
EPOCH = (1980, 1, 1, 0, 0, 0)
MUSL_WHEEL_VERSION = (1, 2)


class Archive:
    """One release archive: its version, OS, architecture, libc variant, and files under the archive's top folder."""

    def __init__(self, path):
        found = ARCHIVE.fullmatch(os.path.basename(path))
        if not found:
            raise ValueError(f"{path} is not a release archive")
        self.path = path
        self.version = found.group(1)
        self.os = found.group(2)
        self.arch = found.group(3)
        self.libc = found.group(4) or ""
        if self.libc and self.os != "linux":
            raise ValueError(f"{path} uses -{self.libc} on non-linux OS {self.os}")
        self.files = read_archive(path)
        with open(path + ".sha256", encoding="utf-8") as file:
            tokens = file.read().split()
        if not tokens:
            raise ValueError(f"{path}.sha256 is empty")
        digest = tokens[0].lower()
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise ValueError(f"{path}.sha256 has invalid digest {digest!r}")
        h = hashlib.sha256()
        with open(path, "rb") as af:
            while chunk := af.read(65536):
                h.update(chunk)
        actual = h.hexdigest()
        if actual != digest:
            raise ValueError(f"SHA-256 mismatch for {path}: sidecar has {digest}, archive is {actual}")
        self.sha256 = digest

    @property
    def is_musl(self):
        return self.libc == "musl"

    @property
    def target(self):
        suffix = f"-{self.libc}" if self.libc else ""
        return f"{self.os}-{self.arch}{suffix}"

    @property
    def stem(self):
        return f"stury-{self.version}-{self.target}"

    @property
    def binary(self):
        return "stury.exe" if self.os == "windows" else "stury"

    def url(self):
        return f"https://github.com/{REPOSITORY}/releases/download/v{self.version}/{os.path.basename(self.path)}"


def read_archive(path):
    """The files of a release archive by their path under its one top folder."""
    files = {}
    if path.endswith(".zip"):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if not info.is_dir():
                    files[info.filename.split("/", 1)[1]] = z.read(info)
    else:
        with tarfile.open(path) as t:
            for member in t.getmembers():
                if member.isfile():
                    files[member.name.split("/", 1)[1]] = t.extractfile(member).read()
    return files


def archives(dist):
    found = [Archive(os.path.join(dist, name)) for name in sorted(os.listdir(dist)) if ARCHIVE.fullmatch(name)]
    if not found:
        raise SystemExit(f"{dist} holds no release archive")
    versions = {a.version for a in found}
    if len(versions) != 1:
        raise SystemExit(f"{dist} holds archives of more than one version: {sorted(versions)}")
    return found


def macos_floor(binary):
    """The macOS major and minor a Mach-O binary's LC_BUILD_VERSION names as its least."""
    magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", binary)
    if magic != 0xFEEDFACF:
        raise ValueError("not a 64-bit little-endian Mach-O binary")
    at = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", binary, at)
        if cmd == LC_BUILD_VERSION:
            minos = struct.unpack_from("<I", binary, at + 12)[0]
            return minos >> 16, (minos >> 8) & 0xFF
        at += size
    raise ValueError("the binary names no LC_BUILD_VERSION")


def macos_formula_name(major):
    """Maps a Mach-O macOS major version to its Homebrew `depends_on macos:` symbol name."""
    name = MACOS_NAMES.get(major)
    if name is not None:
        return name
    if major in (27, 28):
        # Fall back to the newest assigned Homebrew symbol until Homebrew names macOS 27/28.
        return MACOS_NAMES[26]
    raise SystemExit(f"no Homebrew name for macOS {major}; add it to MACOS_NAMES in tools/packages.py")


def glibc_floor(binary):
    """The newest glibc symbol version an ELF binary takes."""
    versions = {tuple(map(int, v.split(b"."))) for v in re.findall(rb"GLIBC_(\d+\.\d+)(?![.\d])", binary)}
    if not versions:
        raise ValueError("the binary takes no versioned glibc symbol")
    return max(versions)


def validate_musl_elf(binary):
    """Verifies a Linux musl binary is an ELF executable without versioned glibc symbol references."""
    if not binary.startswith(b"\x7fELF"):
        raise ValueError("not an ELF binary")
    if re.search(rb"GLIBC_\d+\.\d+(?![.\d])", binary):
        raise ValueError("musl binary unexpectedly references versioned glibc symbols")


def platform_tag(a):
    binary = a.files[a.binary]
    if a.os == "darwin":
        major, minor = macos_floor(binary)
        return f"macosx_{major}_{minor}_{MACOS_ARCH[a.arch]}"
    if a.os == "linux":
        if a.is_musl:
            validate_musl_elf(binary)
            major, minor = MUSL_WHEEL_VERSION
            return f"musllinux_{major}_{minor}_{MACHINE[a.arch]}"
        major, minor = glibc_floor(binary)
        return f"manylinux_{major}_{minor}_{MACHINE[a.arch]}"
    if a.arch != "amd64":
        raise ValueError(f"no wheel tag for windows-{a.arch}")
    return "win_amd64"


def description(readme, version):
    """The README as PyPI shows it: a path into the repository, which PyPI cannot follow, made a link to the tag."""
    raw = f"https://raw.githubusercontent.com/{REPOSITORY}/v{version}/"
    blob = f"https://github.com/{REPOSITORY}/blob/v{version}/"
    text = re.sub(r"(!\[[^\]]*\]\()(?!https?:)([^)\s]+)\)", lambda m: f"{m.group(1)}{raw}{m.group(2)})", readme)
    text = re.sub(
        r'(\b(?:src|srcset)=")(?!https?:|data:)([^"\s]+)"',
        lambda m: f'{m.group(1)}{raw}{m.group(2)}"',
        text,
    )
    return re.sub(
        r"(?<!!)(\[[^\]]*\]\()(?!https?:|#|mailto:)([^)\s]+)\)",
        lambda m: f"{m.group(1)}{blob}{m.group(2)})",
        text,
    )


def metadata(a):
    readme = a.files["README.md"].decode("utf-8").replace("\r\n", "\n")
    head = [
        "Metadata-Version: 2.4",
        "Name: stury",
        f"Version: {a.version}",
        f"Summary: {SUMMARY}",
        "License-Expression: MIT",
        "License-File: LICENSE",
        "License-File: THIRD_PARTY_NOTICES",
        f"Project-URL: Homepage, https://github.com/{REPOSITORY}",
        f"Project-URL: Changelog, https://github.com/{REPOSITORY}/blob/v{a.version}/CHANGELOG.md",
        "Description-Content-Type: text/markdown",
    ]
    return ("\n".join(head) + "\n\n" + description(readme, a.version)).encode("utf-8")


def record_hash(data):
    return "sha256=" + base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()


def write_wheel(a, out):
    """The wheel of archive `a`, written into `out`, and its path."""
    tag = platform_tag(a)
    data, info = f"stury-{a.version}.data", f"stury-{a.version}.dist-info"
    wheel = f"Wheel-Version: 1.0\nGenerator: stury tools/packages.py\nRoot-Is-Purelib: false\nTag: py3-none-{tag}\n"
    entries = [
        (f"{data}/scripts/{a.binary}", a.files[a.binary], 0o755),
        (f"{data}/data/share/man/man1/stury.1", a.files["docs/stury.1"], 0o644),
        (f"{info}/METADATA", metadata(a), 0o644),
        (f"{info}/WHEEL", wheel.encode(), 0o644),
        (f"{info}/licenses/LICENSE", a.files["LICENSE"], 0o644),
        (f"{info}/licenses/THIRD_PARTY_NOTICES", a.files["THIRD_PARTY_NOTICES"], 0o644),
    ]
    record = "".join(f"{name},{record_hash(body)},{len(body)}\n" for name, body, _ in entries) + f"{info}/RECORD,,\n"
    entries.append((f"{info}/RECORD", record.encode(), 0o644))
    path = os.path.join(out, f"stury-{a.version}-py3-none-{tag}.whl")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, body, mode in entries:
            entry = zipfile.ZipInfo(name, EPOCH)
            entry.external_attr = (0o100000 | mode) << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(entry, body)
    return path


def formula(found):
    """The Homebrew formula of the darwin and linux glibc archives, which must all be there."""
    by = {(a.os, a.arch): a for a in found if not a.is_musl}
    missing = [f"{o}-{c}" for o in ("darwin", "linux") for c in ("arm64", "amd64") if (o, c) not in by]
    if missing:
        raise SystemExit(f"the formula needs the archives of {', '.join(missing)}")
    floors = {macos_floor(by["darwin", c].files["stury"])[0] for c in ("arm64", "amd64")}
    floor = macos_formula_name(max(floors))

    def source(o, c, indent):
        a = by[o, c]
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
        f"    depends_on macos: :{floor}\n"
        "    on_arm do\n" + source("darwin", "arm64", 6) + "    end\n"
        "    on_intel do\n" + source("darwin", "amd64", 6) + "    end\n"
        "  end\n"
        "\n"
        "  on_linux do\n"
        "    on_arm do\n" + source("linux", "arm64", 6) + "    end\n"
        "    on_intel do\n" + source("linux", "amd64", 6) + "    end\n"
        "  end\n"
        "\n"
        "  def install\n"
        '    bin.install "stury"\n'
        '    man1.install "docs/stury.1"\n'
        '    prefix.install "LICENSE", "THIRD_PARTY_NOTICES"\n'
        "  end\n"
        "\n"
        "  test do\n"
        '    assert_equal "stury-#{version}", shell_output("#{bin}/stury --version").strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury .a", \'{"a":2}\').strip\n'
        '    assert_equal "2", pipe_output("#{bin}/stury --jsonpath \'$.a\'", \'{"a":2}\').strip\n'
        "  end\n"
        "end\n"
    )


def _yaml_quote(value):
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def _stage_linux_files(a, stage_dir):
    """Writes the binary, man page, and license files from a Linux archive into `stage_dir`."""
    required = [
        ("stury", 0o755),
        ("docs/stury.1", 0o644),
        ("LICENSE", 0o644),
        ("THIRD_PARTY_NOTICES", 0o644),
    ]
    for rel, mode in required:
        if rel not in a.files:
            raise ValueError(f"archive {a.path} is missing required file {rel}")
        dst = os.path.join(stage_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "wb") as f:
            f.write(a.files[rel])
        os.chmod(dst, mode)


def render_nfpm_config(a, packager, stage_dir):
    """Renders a single deterministic nFPM YAML configuration for `packager` (deb, rpm, or apk)."""
    if packager not in ("deb", "rpm", "apk"):
        raise ValueError(f"unsupported nfpm packager: {packager}")
    stage_posix = stage_dir.replace(os.sep, "/")
    lines = [
        'name: "stury"',
        f"arch: {_yaml_quote(a.arch)}",
        'platform: "linux"',
        f"version: {_yaml_quote(a.version)}",
        'release: "1"',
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
            f"  - src: {_yaml_quote(f'{stage_posix}/THIRD_PARTY_NOTICES')}",
            '    dst: "/usr/share/licenses/stury/THIRD_PARTY_NOTICES"',
            "    file_info:",
            "      mode: 0644",
            "      owner: root",
            "      group: root",
        ]
    )
    return "\n".join(lines) + "\n"


def write_nfpm(found, out):
    """Stages Linux archives and writes deterministic nFPM YAML configs for deb, rpm, and apk into `out`."""
    glibc = {a.arch: a for a in found if a.os == "linux" and not a.is_musl}
    musl = {a.arch: a for a in found if a.os == "linux" and a.is_musl}
    missing = [f"linux-{c}" for c in ("amd64", "arm64") if c not in glibc]
    missing.extend(f"linux-{c}-musl" for c in ("amd64", "arm64") if c not in musl)
    if missing:
        raise SystemExit(f"nfpm packaging needs the archives of {', '.join(missing)}")

    os.makedirs(out, exist_ok=True)
    written = []
    for arch in ("amd64", "arm64"):
        glibc_stage = os.path.abspath(os.path.join(out, "stage", f"linux-{arch}"))
        _stage_linux_files(glibc[arch], glibc_stage)
        for packager in ("deb", "rpm"):
            cfg_path = os.path.join(out, f"nfpm-{packager}-{arch}.yaml")
            with open(cfg_path, "w", encoding="utf-8", newline="\n") as f:
                f.write(render_nfpm_config(glibc[arch], packager, glibc_stage))
            written.append(cfg_path)

        musl_stage = os.path.abspath(os.path.join(out, "stage", f"linux-{arch}-musl"))
        _stage_linux_files(musl[arch], musl_stage)
        cfg_path = os.path.join(out, f"nfpm-apk-{arch}.yaml")
        with open(cfg_path, "w", encoding="utf-8", newline="\n") as f:
            f.write(render_nfpm_config(musl[arch], "apk", musl_stage))
        written.append(cfg_path)
    return written


def render_pkgbuild(found):
    """Returns `(PKGBUILD, .SRCINFO)` text for the Arch Linux AUR `stury-bin` package."""
    linux = {a.arch: a for a in found if a.os == "linux" and not a.is_musl}
    missing = [f"linux-{c}" for c in ("amd64", "arm64") if c not in linux]
    if missing:
        raise SystemExit(f"PKGBUILD needs the archives of {', '.join(missing)}")
    amd64 = linux["amd64"]
    arm64 = linux["arm64"]
    version = amd64.version

    pkgbuild = (
        f"# Maintainer: {MAINTAINER}\n"
        "pkgname=stury-bin\n"
        f"pkgver={version}\n"
        "pkgrel=1\n"
        f'pkgdesc="{DESC}"\n'
        "arch=('x86_64' 'aarch64')\n"
        f'url="https://github.com/{REPOSITORY}"\n'
        "license=('MIT')\n"
        "provides=('stury')\n"
        "conflicts=('stury')\n"
        f'source_x86_64=("stury-${{pkgver}}-linux-amd64.tar.gz::https://github.com/{REPOSITORY}/releases/download/v${{pkgver}}/stury-${{pkgver}}-linux-amd64.tar.gz")\n'
        f'source_aarch64=("stury-${{pkgver}}-linux-arm64.tar.gz::https://github.com/{REPOSITORY}/releases/download/v${{pkgver}}/stury-${{pkgver}}-linux-arm64.tar.gz")\n'
        f"sha256sums_x86_64=('{amd64.sha256}')\n"
        f"sha256sums_aarch64=('{arm64.sha256}')\n"
        "\n"
        "package() {\n"
        '  local _arch="amd64"\n'
        '  if [ "$CARCH" = "aarch64" ]; then\n'
        '    _arch="arm64"\n'
        "  fi\n"
        '  local _dir="${srcdir}/stury-${pkgver}-linux-${_arch}"\n'
        '  install -Dm755 "${_dir}/stury" "${pkgdir}/usr/bin/stury"\n'
        '  install -Dm644 "${_dir}/docs/stury.1" "${pkgdir}/usr/share/man/man1/stury.1"\n'
        '  install -Dm644 "${_dir}/LICENSE" "${pkgdir}/usr/share/licenses/${pkgname}/LICENSE"\n'
        '  install -Dm644 "${_dir}/THIRD_PARTY_NOTICES" "${pkgdir}/usr/share/licenses/${pkgname}/THIRD_PARTY_NOTICES"\n'
        "}\n"
    )

    srcinfo = (
        "pkgbase = stury-bin\n"
        f"\tpkgdesc = {DESC}\n"
        f"\tpkgver = {version}\n"
        "\tpkgrel = 1\n"
        f"\turl = https://github.com/{REPOSITORY}\n"
        "\tarch = x86_64\n"
        "\tarch = aarch64\n"
        "\tlicense = MIT\n"
        "\tprovides = stury\n"
        "\tconflicts = stury\n"
        f"\tsource_x86_64 = stury-{version}-linux-amd64.tar.gz::{amd64.url()}\n"
        f"\tsha256sums_x86_64 = {amd64.sha256}\n"
        f"\tsource_aarch64 = stury-{version}-linux-arm64.tar.gz::{arm64.url()}\n"
        f"\tsha256sums_aarch64 = {arm64.sha256}\n"
        "\n"
        "pkgname = stury-bin\n"
    )
    return pkgbuild, srcinfo


def write_pkgbuild(found, out):
    """Writes `PKGBUILD` and `.SRCINFO` into `out` and returns their paths."""
    pkgbuild, srcinfo = render_pkgbuild(found)
    os.makedirs(out, exist_ok=True)
    pkgbuild_path = os.path.join(out, "PKGBUILD")
    srcinfo_path = os.path.join(out, ".SRCINFO")
    with open(pkgbuild_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(pkgbuild)
    with open(srcinfo_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(srcinfo)
    return [pkgbuild_path, srcinfo_path]


def scoop_manifest(found):
    """Returns the formatted Windows Scoop manifest (`stury.json`) for the windows-amd64 archive."""
    win = next((a for a in found if a.os == "windows" and a.arch == "amd64"), None)
    if win is None:
        raise SystemExit("the Scoop manifest needs the archive of windows-amd64")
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
                    "url": f"https://github.com/{REPOSITORY}/releases/download/v$version/stury-$version-windows-amd64.zip",
                    "extract_dir": "stury-$version-windows-amd64",
                    "hash": {
                        "url": "$url.sha256",
                    },
                }
            }
        },
    }
    return json.dumps(payload, indent=2) + "\n"


def render_winget_manifests(found):
    """Returns a dict mapping filename -> YAML content for winget 1.6.0 multi-file manifests."""
    win = next((a for a in found if a.os == "windows" and a.arch == "amd64"), None)
    if win is None:
        raise SystemExit("winget manifests need the archive of windows-amd64")
    v = win.version
    sv = WINGET_SCHEMA_VERSION

    version_yaml = (
        f"# yaml-language-server: $schema=https://aka.ms/winget-manifest.version.{sv}.schema.json\n"
        f"PackageIdentifier: {WINGET_ID}\n"
        f"PackageVersion: {v}\n"
        "DefaultLocale: en-US\n"
        "ManifestType: version\n"
        f"ManifestVersion: {sv}\n"
    )

    installer_yaml = (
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
    )

    locale_yaml = (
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
    )

    return {
        f"{WINGET_ID}.yaml": version_yaml,
        f"{WINGET_ID}.installer.yaml": installer_yaml,
        f"{WINGET_ID}.locale.en-US.yaml": locale_yaml,
    }


def write_winget(found, out):
    """Writes the winget 1.6.0 multi-file manifests into `out` and returns their paths."""
    manifests = render_winget_manifests(found)
    os.makedirs(out, exist_ok=True)
    written = []
    for name, body in manifests.items():
        path = os.path.join(out, name)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(body)
        written.append(path)
    return written


def main(argv):
    if len(argv) == 3 and argv[0] == "wheels":
        os.makedirs(argv[2], exist_ok=True)
        for a in archives(argv[1]):
            print(write_wheel(a, argv[2]))
    elif len(argv) == 2 and argv[0] == "formula":
        sys.stdout.write(formula(archives(argv[1])))
    elif len(argv) == 3 and argv[0] == "nfpm":
        for path in write_nfpm(archives(argv[1]), argv[2]):
            print(path)
    elif len(argv) == 3 and argv[0] == "pkgbuild":
        for path in write_pkgbuild(archives(argv[1]), argv[2]):
            print(path)
    elif len(argv) == 2 and argv[0] == "scoop":
        sys.stdout.write(scoop_manifest(archives(argv[1])))
    elif len(argv) == 3 and argv[0] == "winget":
        for path in write_winget(archives(argv[1]), argv[2]):
            print(path)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
