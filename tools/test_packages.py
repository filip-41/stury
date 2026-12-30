#!/usr/bin/env python3
"""Unit tests for tools/packages.py (Homebrew, nFPM, AUR PKGBUILD, Scoop, winget, and stury-cli wheels)."""

from __future__ import annotations

import base64
import contextlib
import csv
import email.parser
import hashlib
import io
import json
import stat
import struct
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import packages  # noqa: E402


def make_macho(major: int, minor: int = 0) -> bytes:
    """Build a minimal 64-bit little-endian Mach-O header with one LC_BUILD_VERSION load command."""
    cmd_size = 24
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, cmd_size, 0, 0)
    minos = (major << 16) | (minor << 8)
    load_cmd = struct.pack("<IIIIII", packages.LC_BUILD_VERSION, cmd_size, 1, minos, minos, 0)
    return header + load_cmd + b"\x00" * 16


def make_macho_version_min(major: int, minor: int = 0) -> bytes:
    """Build a minimal 64-bit little-endian Mach-O header with one LC_VERSION_MIN_MACOSX load command."""
    cmd_size = 16
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x01000007, 3, 2, 1, cmd_size, 0, 0)
    ver = (major << 16) | (minor << 8)
    load_cmd = struct.pack("<IIII", packages.LC_VERSION_MIN_MACOSX, cmd_size, ver, ver)
    return header + load_cmd + b"\x00" * 16


def make_elf(glibc_versions: tuple[str, ...] = ("2.17", "2.34", "2.35")) -> bytes:
    """Build a synthetic ELF blob containing versioned GLIBC symbol markers."""
    symbols = b"\x00".join(f"GLIBC_{v}".encode("ascii") for v in glibc_versions)
    return b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + symbols + b"\x00"


def _make_elf64_with_phdrs(p_types: tuple[int, ...], tail: bytes = b"") -> bytes:
    """Build a minimal 64-bit little-endian ELF executable with the given program header p_types."""
    ehdr = bytearray(64)
    ehdr[0:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 2, 62, 1, 0, 64, 0, 0, 64, 56, len(p_types), 0, 0, 0)
    phdrs = bytearray()
    for pt in p_types:
        ph = bytearray(56)
        struct.pack_into("<I", ph, 0, pt)
        phdrs.extend(ph)
    return bytes(ehdr) + bytes(phdrs) + tail


def make_static_musl_elf() -> bytes:
    """Build a synthetic static musl ELF64 binary with PT_LOAD only and zero GLIBC references."""
    return _make_elf64_with_phdrs((1,), b"musl-static-stury\x00")


def make_dynamic_musl_elf() -> bytes:
    """Build a synthetic dynamically-linked musl ELF64 binary with PT_INTERP and zero GLIBC references."""
    return _make_elf64_with_phdrs((1, packages.PT_INTERP), b"/lib/ld-musl-x86_64.so.1\x00")


def make_release_files(binary_name: str, binary_bytes: bytes, version: str) -> dict[str, bytes]:
    return {
        binary_name: binary_bytes,
        "LICENSE": b"MIT License\n",
        "THIRD_PARTY_NOTICES.md": b"# Third-Party Notices\n",
        "README.md": b"# stury\n",
        "docs/stury.1": f'.TH STURY 1 "2026-12-01" "stury {version}" "General Commands Manual"\n'.encode("utf-8"),
        "capi/stury.h": f'#define STURY_VERSION_STRING "{version}"\n'.encode("utf-8"),
    }


def write_tar_gz(dist: Path, stem: str, files: dict[str, bytes]) -> tuple[Path, str]:
    archive = dist / f"{stem}.tar.gz"
    with tarfile.open(archive, "w:gz") as tf:
        for rel, body in files.items():
            info = tarfile.TarInfo(f"{stem}/{rel}")
            info.size = len(body)
            info.mode = 0o755 if rel in ("stury", "stury.exe") else 0o644
            tf.addfile(info, io.BytesIO(body))
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (dist / f"{archive.name}.sha256").write_text(f"{digest}  {archive.name}\n", encoding="utf-8")
    return archive, digest


def write_zip(dist: Path, stem: str, files: dict[str, bytes]) -> tuple[Path, str]:
    archive = dist / f"{stem}.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as zf:
        for rel, body in files.items():
            zf.writestr(f"{stem}/{rel}", body)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (dist / f"{archive.name}.sha256").write_text(f"{digest}  {archive.name}\n", encoding="utf-8")
    return archive, digest


def populate_dist(
    dist: Path,
    *,
    version: str = "0.6.0",
    macos_major: int | None = 15,
    macos_minor: int = 0,
    include_musl: bool = True,
) -> dict[str, str]:
    shas: dict[str, str] = {}
    macos_bin = make_macho(macos_major, macos_minor) if macos_major is not None else b"not-a-macho-stub"
    targets: list[tuple[str, bytes]] = [
        ("macos-aarch64", macos_bin),
        ("macos-x86_64", macos_bin),
        ("linux-x86_64", make_elf(("2.17", "2.35", "2.34"))),
        ("linux-aarch64", make_elf(("2.17", "2.35"))),
    ]
    if include_musl:
        targets.extend(
            [
                ("linux-x86_64-musl", make_static_musl_elf()),
                ("linux-aarch64-musl", make_static_musl_elf()),
            ]
        )
    for target, binary in targets:
        stem = f"stury-{version}-{target}"
        _, shas[target] = write_tar_gz(dist, stem, make_release_files("stury", binary, version))
    win_stem = f"stury-{version}-windows-x86_64"
    _, shas["windows-x86_64"] = write_zip(dist, win_stem, make_release_files("stury.exe", b"MZ\x90\x00", version))
    return shas


class PackagesTest(unittest.TestCase):
    def test_desc_follows_homebrew_rules(self) -> None:
        self.assertLessEqual(len(packages.DESC), 80)
        first_word = packages.DESC.split()[0].lower()
        self.assertNotIn(first_word, {"a", "an", "the"})
        self.assertFalse(packages.DESC.endswith("."))

    def test_binary_floor_parsers(self) -> None:
        self.assertEqual(packages.macos_floor(make_macho(15, 2)), (15, 2))
        self.assertEqual(packages.macos_floor(make_macho(26, 0)), (26, 0))
        self.assertEqual(packages.macos_floor(make_macho_version_min(10, 15)), (10, 15))
        self.assertEqual(packages.macos_floor(make_macho_version_min(11, 0)), (11, 0))
        self.assertEqual(packages.glibc_floor(make_elf(("2.17", "2.35", "2.34"))), (2, 35))
        packages.validate_musl_elf(make_static_musl_elf())
        with self.assertRaises(ValueError):
            packages.macos_floor(b"\x00" * 64)
        with self.assertRaises(ValueError):
            packages.macos_floor(b"short")
        with self.assertRaises(ValueError):
            packages.glibc_floor(b"\x7fELFno_glibc_here")
        with self.assertRaises(ValueError):
            packages.validate_musl_elf(b"not-an-elf")
        with self.assertRaises(ValueError):
            packages.validate_musl_elf(make_elf(("2.17", "2.35")))
        with self.assertRaises(ValueError):
            packages.validate_musl_elf(make_dynamic_musl_elf())

    def test_non_linux_musl_archive_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp)
            bad, _ = write_tar_gz(
                dist,
                "stury-0.6.0-macos-aarch64-musl",
                make_release_files("stury", make_macho(15), "0.6.0"),
            )
            with self.assertRaises(ValueError):
                packages.Archive(str(bad))

    def test_formula_end_to_end_ignores_musl_and_handles_macos_versions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            shas = populate_dist(dist, version="0.6.0", macos_major=15, macos_minor=0, include_musl=True)
            # Non-archive release files (.deb/.rpm/.apk/.whl) in dist/ must be ignored cleanly.
            (dist / "stury_0.6.0_amd64.deb").write_bytes(b"deb")
            (dist / "stury-0.6.0-1.x86_64.rpm").write_bytes(b"rpm")
            (dist / "stury-0.6.0-r0.x86_64.apk").write_bytes(b"apk")

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["formula", str(dist)])
            rb = buf.getvalue()
            self.assertIn("class Stury < Formula", rb)
            self.assertIn(f'desc "{packages.DESC}"', rb)
            self.assertIn('version "0.6.0"', rb)
            self.assertIn("depends_on macos: :sequoia", rb)
            for target in ("macos-aarch64", "macos-x86_64", "linux-aarch64", "linux-x86_64"):
                self.assertIn(shas[target], rb)
                self.assertIn(f"stury-0.6.0-{target}.tar.gz", rb)
            self.assertNotIn("-musl.tar.gz", rb)
            self.assertIn('bin.install "stury"', rb)
            self.assertIn('man1.install "docs/stury.1"', rb)
            self.assertIn('prefix.install "LICENSE", "THIRD_PARTY_NOTICES.md"', rb)

        # macOS 26 (tahoe) and forward-compat 27/28 handling.
        for major, want_symbol in ((26, "tahoe"), (27, "tahoe"), (28, "tahoe")):
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                populate_dist(dist, version="0.6.0", macos_major=major, macos_minor=0, include_musl=False)
                rb = packages.render_formula(packages.load_archives(str(dist)))
                self.assertIn(f"depends_on macos: :{want_symbol}", rb)

        # Graceful fallback when no Mach-O binary is present in macOS archives.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.6.0", macos_major=None, include_musl=False)
            rb = packages.render_formula(packages.load_archives(str(dist)))
            self.assertIn("class Stury < Formula", rb)
            self.assertNotIn("depends_on macos:", rb)

        # Unknown macOS major fails cleanly.
        with self.assertRaises(SystemExit):
            packages.macos_formula_name(99)

    def test_nfpm_config_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "nfpm"
            dist.mkdir()
            populate_dist(dist, version="0.6.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["nfpm", str(dist), str(out)])

            expected_cfgs = [
                "nfpm-apk-amd64.yaml",
                "nfpm-apk-arm64.yaml",
                "nfpm-deb-amd64.yaml",
                "nfpm-deb-arm64.yaml",
                "nfpm-rpm-amd64.yaml",
                "nfpm-rpm-arm64.yaml",
            ]
            actual_cfgs = sorted(p.name for p in out.glob("nfpm-*.yaml"))
            self.assertEqual(actual_cfgs, expected_cfgs)

            deb_amd64 = (out / "nfpm-deb-amd64.yaml").read_text(encoding="utf-8")
            self.assertIn('name: "stury"', deb_amd64)
            self.assertIn('arch: "amd64"', deb_amd64)
            self.assertIn('version: "0.6.0"', deb_amd64)
            self.assertIn('release: "1"', deb_amd64)
            self.assertIn('"libc6 (>= 2.35)"', deb_amd64)
            self.assertIn('dst: "/usr/bin/stury"', deb_amd64)
            self.assertIn('dst: "/usr/share/man/man1/stury.1"', deb_amd64)
            self.assertIn('dst: "/usr/share/licenses/stury/LICENSE"', deb_amd64)
            self.assertIn('dst: "/usr/share/licenses/stury/THIRD_PARTY_NOTICES.md"', deb_amd64)

            rpm_arm64 = (out / "nfpm-rpm-arm64.yaml").read_text(encoding="utf-8")
            self.assertIn('arch: "arm64"', rpm_arm64)
            self.assertIn('release: "1"', rpm_arm64)
            self.assertIn('"glibc >= 2.35"', rpm_arm64)

            apk_amd64 = (out / "nfpm-apk-amd64.yaml").read_text(encoding="utf-8")
            self.assertIn('release: "0"', apk_amd64)
            self.assertIn("depends: []", apk_amd64)
            self.assertIn("/stage/linux-x86_64-musl/stury", apk_amd64)

            # Verify staged files exist with proper permissions.
            for stage_name in ("linux-x86_64", "linux-aarch64", "linux-x86_64-musl", "linux-aarch64-musl"):
                staged_bin = out / "stage" / stage_name / "stury"
                self.assertTrue(staged_bin.is_file())
                self.assertEqual(stat.S_IMODE(staged_bin.stat().st_mode), 0o755)
                self.assertTrue((out / "stage" / stage_name / "docs" / "stury.1").is_file())
                self.assertTrue((out / "stage" / stage_name / "LICENSE").is_file())
                self.assertTrue((out / "stage" / stage_name / "THIRD_PARTY_NOTICES.md").is_file())

        # Missing musl archives should fail cleanly for nfpm.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.6.0", include_musl=False)
            with self.assertRaises(SystemExit):
                packages.write_nfpm(packages.load_archives(str(dist)), str(Path(tmp) / "nfpm"))

        # Musl archive containing a glibc-linked binary should be rejected.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.6.0", include_musl=True)
            write_tar_gz(
                dist,
                "stury-0.6.0-linux-x86_64-musl",
                make_release_files("stury", make_elf(("2.35",)), "0.6.0"),
            )
            with self.assertRaises(ValueError):
                packages.write_nfpm(packages.load_archives(str(dist)), str(Path(tmp) / "nfpm"))

    def test_pkgbuild_and_srcinfo_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "aur"
            dist.mkdir()
            shas = populate_dist(dist, version="0.6.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["pkgbuild", str(dist), str(out)])

            pkgbuild = (out / "PKGBUILD").read_text(encoding="utf-8")
            srcinfo = (out / ".SRCINFO").read_text(encoding="utf-8")

            self.assertIn("pkgname=stury-bin", pkgbuild)
            self.assertIn("pkgver=0.6.0", pkgbuild)
            self.assertIn("arch=('x86_64' 'aarch64')", pkgbuild)
            self.assertIn("provides=('stury')", pkgbuild)
            self.assertIn("conflicts=('stury')", pkgbuild)
            self.assertIn(f"sha256sums_x86_64=('{shas['linux-x86_64']}')", pkgbuild)
            self.assertIn(f"sha256sums_aarch64=('{shas['linux-aarch64']}')", pkgbuild)
            self.assertIn('install -Dm755 "${_dir}/stury" "${pkgdir}/usr/bin/stury"', pkgbuild)
            self.assertIn('install -Dm644 "${_dir}/docs/stury.1" "${pkgdir}/usr/share/man/man1/stury.1"', pkgbuild)
            self.assertIn("THIRD_PARTY_NOTICES.md", pkgbuild)

            self.assertIn("pkgbase = stury-bin", srcinfo)
            self.assertIn("\tpkgver = 0.6.0", srcinfo)
            self.assertIn(f"\tsha256sums_x86_64 = {shas['linux-x86_64']}", srcinfo)
            self.assertIn(f"\tsha256sums_aarch64 = {shas['linux-aarch64']}", srcinfo)
            self.assertTrue(srcinfo.endswith("\npkgname = stury-bin\n"))

        # Prerelease versions sanitize `-` in Arch `pkgver` while keeping `_pkgver` for URLs.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.7.0-rc.1", include_musl=False)
            pkgbuild, srcinfo = packages.render_pkgbuild(packages.load_archives(str(dist)))
            self.assertIn("\n_pkgver=0.7.0-rc.1\n", pkgbuild)
            self.assertIn("\npkgver=0.7.0_rc.1\n", pkgbuild)
            self.assertNotIn("\npkgver=0.7.0-rc.1", pkgbuild)
            self.assertIn("releases/download/v${_pkgver}/stury-${_pkgver}-linux-x86_64.tar.gz", pkgbuild)
            self.assertIn("\tpkgver = 0.7.0_rc.1\n", srcinfo)
            self.assertIn("releases/download/v0.7.0-rc.1/stury-0.7.0-rc.1-linux-x86_64.tar.gz", srcinfo)

    def test_scoop_manifest_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            shas = populate_dist(dist, version="0.6.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["scoop", str(dist)])

            manifest = json.loads(buf.getvalue())
            self.assertEqual(manifest["version"], "0.6.0")
            self.assertEqual(manifest["license"], "MIT")
            self.assertEqual(manifest["bin"], "stury.exe")
            self.assertEqual(manifest["checkver"], "github")
            arch64 = manifest["architecture"]["64bit"]
            self.assertEqual(
                arch64["url"],
                f"https://github.com/{packages.REPOSITORY}/releases/download/v0.6.0/stury-0.6.0-windows-x86_64.zip",
            )
            self.assertEqual(arch64["hash"], shas["windows-x86_64"])
            self.assertEqual(arch64["extract_dir"], "stury-0.6.0-windows-x86_64")
            auto64 = manifest["autoupdate"]["architecture"]["64bit"]
            self.assertEqual(auto64["hash"]["url"], "$url.sha256")
            self.assertIn("$version", auto64["url"])

    def test_winget_manifests_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "winget"
            dist.mkdir()
            shas = populate_dist(dist, version="0.6.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["winget", str(dist), str(out)])

            ver_file = out / "filip-41.stury.yaml"
            inst_file = out / "filip-41.stury.installer.yaml"
            loc_file = out / "filip-41.stury.locale.en-US.yaml"
            self.assertTrue(ver_file.is_file())
            self.assertTrue(inst_file.is_file())
            self.assertTrue(loc_file.is_file())

            ver_text = ver_file.read_text(encoding="utf-8")
            self.assertIn("winget-manifest.version.1.6.0.schema.json", ver_text)
            self.assertIn("PackageIdentifier: filip-41.stury", ver_text)
            self.assertIn("PackageVersion: 0.6.0", ver_text)
            self.assertIn("ManifestType: version", ver_text)
            self.assertIn("ManifestVersion: 1.6.0", ver_text)

            inst_text = inst_file.read_text(encoding="utf-8")
            self.assertIn("winget-manifest.installer.1.6.0.schema.json", inst_text)
            self.assertIn("InstallerType: zip", inst_text)
            self.assertIn("NestedInstallerType: portable", inst_text)
            self.assertIn("RelativeFilePath: stury-0.6.0-windows-x86_64\\stury.exe", inst_text)
            self.assertIn("PortableCommandAlias: stury", inst_text)
            self.assertIn("Architecture: x64", inst_text)
            self.assertIn(f"InstallerSha256: {shas['windows-x86_64'].upper()}", inst_text)

            loc_text = loc_file.read_text(encoding="utf-8")
            self.assertIn("winget-manifest.defaultLocale.1.6.0.schema.json", loc_text)
            self.assertIn("Publisher: filip-41", loc_text)
            self.assertIn("PackageName: stury", loc_text)
            self.assertIn("License: MIT", loc_text)
            self.assertIn(f"ShortDescription: {packages.DESC}", loc_text)
            self.assertIn("ManifestType: defaultLocale", loc_text)

    def test_missing_archive_and_mixed_versions_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            write_tar_gz(dist, "stury-0.6.0-linux-x86_64", make_release_files("stury", make_elf(), "0.6.0"))
            found = packages.load_archives(str(dist))
            with self.assertRaises(SystemExit):
                packages.render_formula(found)
            with self.assertRaises(SystemExit):
                packages.render_pkgbuild(found)
            with self.assertRaises(SystemExit):
                packages.render_scoop(found)
            with self.assertRaises(SystemExit):
                packages.render_winget(found)

            write_tar_gz(dist, "stury-0.7.0-linux-aarch64", make_release_files("stury", make_elf(), "0.7.0"))
            with self.assertRaises(SystemExit):
                packages.load_archives(str(dist))

    def test_corrupt_or_mismatched_sha256_sidecar_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            archive, digest = write_tar_gz(
                dist,
                "stury-0.6.0-linux-x86_64",
                make_release_files("stury", make_elf(), "0.6.0"),
            )
            sidecar = dist / f"{archive.name}.sha256"

            # Wrong valid-hex digest rejected.
            bad_digest = ("0" if digest[0] != "0" else "1") + digest[1:]
            sidecar.write_text(f"{bad_digest}  {archive.name}\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                packages.Archive(str(archive))

            # Non-hex / truncated digest rejected.
            sidecar.write_text(f"not-a-sha256  {archive.name}\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                packages.Archive(str(archive))

    def test_cli_wheels_generation_and_pep427_integrity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "wheels"
            dist.mkdir()
            populate_dist(dist, version="0.7.0", macos_major=11, macos_minor=0, include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["cli-wheels", str(dist), str(out)])

            expected_wheels = sorted(
                [
                    "stury_cli-0.7.0-py3-none-manylinux_2_17_x86_64.musllinux_1_1_x86_64.whl",
                    "stury_cli-0.7.0-py3-none-manylinux_2_17_aarch64.musllinux_1_1_aarch64.whl",
                    "stury_cli-0.7.0-py3-none-macosx_11_0_arm64.whl",
                    "stury_cli-0.7.0-py3-none-macosx_11_0_x86_64.whl",
                    "stury_cli-0.7.0-py3-none-win_amd64.whl",
                ]
            )
            actual_wheels = sorted(p.name for p in out.glob("*.whl"))
            self.assertEqual(actual_wheels, expected_wheels)

            for whl_name in expected_wheels:
                whl_path = out / whl_name
                sha_path = out / f"{whl_name}.sha256"
                self.assertTrue(sha_path.is_file())
                expected_sha = hashlib.sha256(whl_path.read_bytes()).hexdigest()
                self.assertEqual(sha_path.read_text(encoding="utf-8"), f"{expected_sha}  {whl_name}\n")

                is_win = whl_name.endswith("win_amd64.whl")
                bin_name = "stury.exe" if is_win else "stury"
                script_path = f"stury_cli-0.7.0.data/scripts/{bin_name}"
                dist_info = "stury_cli-0.7.0.dist-info"

                with zipfile.ZipFile(whl_path, "r") as zf:
                    names = set(zf.namelist())
                    self.assertIn(script_path, names)
                    self.assertIn(f"{dist_info}/METADATA", names)
                    self.assertIn(f"{dist_info}/WHEEL", names)
                    self.assertIn(f"{dist_info}/LICENSE", names)
                    self.assertIn(f"{dist_info}/THIRD_PARTY_NOTICES.md", names)
                    self.assertIn(f"{dist_info}/RECORD", names)

                    # Verify 0o755 executable bit on script entry.
                    bin_info = zf.getinfo(script_path)
                    self.assertEqual(bin_info.create_system, 3)
                    self.assertEqual(stat.S_IMODE(bin_info.external_attr >> 16), 0o755)
                    self.assertTrue(stat.S_ISREG(bin_info.external_attr >> 16))

                    # Verify strict Core Metadata 2.1 RFC 822 headers (no invalid License-File under 2.1).
                    meta = zf.read(f"{dist_info}/METADATA").decode("utf-8")
                    msg = email.parser.Parser().parsestr(meta)
                    self.assertEqual(msg.defects, [])
                    self.assertEqual(msg["Metadata-Version"], "2.1")
                    self.assertEqual(msg["Name"], "stury-cli")
                    self.assertEqual(msg["Version"], "0.7.0")
                    self.assertEqual(msg["Summary"], packages.DESC)
                    self.assertEqual(msg["License"], "MIT")
                    self.assertIsNone(msg.get_all("License-File"))
                    allowed_21_headers = {
                        "metadata-version",
                        "name",
                        "version",
                        "summary",
                        "home-page",
                        "project-url",
                        "author-email",
                        "license",
                        "requires-python",
                        "description-content-type",
                    }
                    self.assertTrue({k.lower() for k in msg.keys()}.issubset(allowed_21_headers))
                    self.assertTrue(msg.get_payload().strip())

                    # Verify WHEEL tags (separate Tag: line per platform tag per PEP 427).
                    wheel_txt = zf.read(f"{dist_info}/WHEEL").decode("utf-8")
                    self.assertIn("Wheel-Version: 1.0\n", wheel_txt)
                    self.assertIn("Root-Is-Purelib: false\n", wheel_txt)
                    plat_part = whl_name.removeprefix("stury_cli-0.7.0-py3-none-").removesuffix(".whl")
                    for single_tag in plat_part.split("."):
                        self.assertIn(f"Tag: py3-none-{single_tag}\n", wheel_txt)

                    # Verify every RECORD hash & size matches actual archive contents.
                    rec_text = zf.read(f"{dist_info}/RECORD").decode("utf-8")
                    rows = list(csv.reader(io.StringIO(rec_text)))
                    self.assertEqual({r[0] for r in rows}, names)
                    for entry_path, rec_hash, rec_size in rows:
                        if entry_path == f"{dist_info}/RECORD":
                            self.assertEqual(rec_hash, "")
                            self.assertEqual(rec_size, "")
                        else:
                            payload = zf.read(entry_path)
                            want_hash = (
                                "sha256="
                                + base64.urlsafe_b64encode(hashlib.sha256(payload).digest())
                                .rstrip(b"=")
                                .decode("ascii")
                            )
                            self.assertEqual(rec_hash, want_hash)
                            self.assertEqual(int(rec_size), len(payload))

        # Verify macOS LC_BUILD_VERSION minos (e.g., 15.2) is reflected in macOS wheel tags.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "wheels"
            dist.mkdir()
            populate_dist(dist, version="0.7.0", macos_major=15, macos_minor=2, include_musl=True)
            packages.write_cli_wheels(packages.load_archives(str(dist)), str(out))
            self.assertTrue((out / "stury_cli-0.7.0-py3-none-macosx_15_2_arm64.whl").is_file())
            self.assertTrue((out / "stury_cli-0.7.0-py3-none-macosx_15_2_x86_64.whl").is_file())

        # Missing musl archives should fail cleanly.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.7.0", include_musl=False)
            with self.assertRaises(SystemExit):
                packages.write_cli_wheels(packages.load_archives(str(dist)), str(Path(tmp) / "wheels"))

        # Musl archive with glibc references or PT_INTERP (dynamically linked) should fail cleanly.
        for bad_musl in (make_elf(("2.35",)), make_dynamic_musl_elf()):
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                populate_dist(dist, version="0.7.0", include_musl=True)
                write_tar_gz(
                    dist,
                    "stury-0.7.0-linux-x86_64-musl",
                    make_release_files("stury", bad_musl, "0.7.0"),
                )
                with self.assertRaises(ValueError):
                    packages.write_cli_wheels(packages.load_archives(str(dist)), str(Path(tmp) / "wheels"))


if __name__ == "__main__":
    unittest.main()
