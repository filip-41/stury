#!/usr/bin/env python3
"""Unit tests for tools/packages.py (PyPI wheels, Homebrew, nFPM, AUR PKGBUILD, Scoop, and winget)."""

import contextlib
import hashlib
import io
import json
import os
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
    """Builds a minimal 64-bit little-endian Mach-O header with one LC_BUILD_VERSION load command."""
    # mach_header_64: magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved
    cmd_size = 24
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, cmd_size, 0, 0)
    # build_version_command: cmd, cmdsize, platform(1=macOS), minos, sdk, ntools
    minos = (major << 16) | (minor << 8)
    load_cmd = struct.pack("<IIIIII", packages.LC_BUILD_VERSION, cmd_size, 1, minos, minos, 0)
    return header + load_cmd + b"\x00" * 16


def make_elf(glibc_versions: tuple[str, ...] = ("2.17", "2.34", "2.35")) -> bytes:
    """Builds a synthetic ELF blob containing versioned GLIBC symbol markers."""
    symbols = b"\x00".join(f"GLIBC_{v}".encode("ascii") for v in glibc_versions)
    return b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + symbols + b"\x00"


def make_static_musl_elf() -> bytes:
    """Builds a synthetic static musl ELF blob with zero GLIBC symbol references."""
    return b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + b"musl-static-stury\x00"


def make_release_files(binary_name: str, binary_bytes: bytes, version: str) -> dict[str, bytes]:
    readme = (
        "# stury\n\n"
        '<picture><source srcset="playground/header.png"><img src="playground/header-light.png"></picture>\n'
        "![logo](docs/logo.png)\n"
        "See [CLI reference](docs/cli.md#flags) and [upstream](https://example.com) or [anchor](#top).\n"
    ).encode("utf-8")
    return {
        binary_name: binary_bytes,
        "LICENSE": b"MIT License\n",
        "THIRD_PARTY_NOTICES": b"Third-party notices\n",
        "README.md": readme,
        "CHANGELOG.md": f"# Changelog\n\n## {version}\n\n- Release notes.\n".encode("utf-8"),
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
    version: str = "0.4.0",
    macos_major: int = 15,
    macos_minor: int = 0,
    include_musl: bool = True,
) -> dict[str, str]:
    shas: dict[str, str] = {}
    targets: list[tuple[str, bytes]] = [
        ("darwin-arm64", make_macho(macos_major, macos_minor)),
        ("darwin-amd64", make_macho(macos_major, macos_minor)),
        ("linux-amd64", make_elf(("2.17", "2.35", "2.34"))),
        ("linux-arm64", make_elf(("2.17", "2.35"))),
    ]
    if include_musl:
        targets.extend(
            [
                ("linux-amd64-musl", make_static_musl_elf()),
                ("linux-arm64-musl", make_static_musl_elf()),
            ]
        )
    for target, binary in targets:
        stem = f"stury-{version}-{target}"
        _, shas[target] = write_tar_gz(dist, stem, make_release_files("stury", binary, version))
    win_stem = f"stury-{version}-windows-amd64"
    _, shas["windows-amd64"] = write_zip(dist, win_stem, make_release_files("stury.exe", b"MZ\x90\x00", version))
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
        self.assertEqual(packages.glibc_floor(make_elf(("2.17", "2.35", "2.34"))), (2, 35))
        packages.validate_musl_elf(make_static_musl_elf())
        with self.assertRaises(ValueError):
            packages.macos_floor(b"\x00" * 64)
        with self.assertRaises(ValueError):
            packages.glibc_floor(b"\x7fELFno_glibc_here")
        with self.assertRaises(ValueError):
            packages.validate_musl_elf(b"not-an-elf")
        with self.assertRaises(ValueError):
            packages.validate_musl_elf(make_elf(("2.17", "2.35")))

    def test_non_linux_musl_archive_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp)
            bad, _ = write_tar_gz(dist, "stury-0.4.0-darwin-arm64-musl", make_release_files("stury", make_macho(15), "0.4.0"))
            with self.assertRaises(ValueError):
                packages.Archive(str(bad))

    def test_wheels_end_to_end_including_musllinux_and_determinism(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out1 = root / "wheels1"
            out2 = root / "wheels2"
            dist.mkdir()
            populate_dist(dist, version="0.4.0", macos_major=15, macos_minor=0, include_musl=True)
            # Non-archive release files (.deb/.rpm/.apk) in dist/ must be ignored cleanly.
            (dist / "stury_0.4.0_amd64.deb").write_bytes(b"deb")
            (dist / "stury-0.4.0-1.x86_64.rpm").write_bytes(b"rpm")
            (dist / "stury-0.4.0-r0.x86_64.apk").write_bytes(b"apk")

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["wheels", str(dist), str(out1)])
            built = sorted(p.name for p in out1.iterdir())
            self.assertEqual(
                built,
                [
                    "stury-0.4.0-py3-none-macosx_15_0_arm64.whl",
                    "stury-0.4.0-py3-none-macosx_15_0_x86_64.whl",
                    "stury-0.4.0-py3-none-manylinux_2_35_aarch64.whl",
                    "stury-0.4.0-py3-none-manylinux_2_35_x86_64.whl",
                    "stury-0.4.0-py3-none-musllinux_1_2_aarch64.whl",
                    "stury-0.4.0-py3-none-musllinux_1_2_x86_64.whl",
                    "stury-0.4.0-py3-none-win_amd64.whl",
                ],
            )

            # Verify wheel layout, executable mode, RECORD hashes, and README link rewriting.
            for whl in sorted(out1.iterdir()):
                with zipfile.ZipFile(whl) as zf:
                    names = set(zf.namelist())
                    is_win = "win_amd64" in whl.name
                    bin_entry = "stury-0.4.0.data/scripts/" + ("stury.exe" if is_win else "stury")
                    self.assertIn(bin_entry, names)
                    self.assertIn("stury-0.4.0.data/data/share/man/man1/stury.1", names)
                    self.assertIn("stury-0.4.0.dist-info/METADATA", names)
                    self.assertIn("stury-0.4.0.dist-info/WHEEL", names)
                    self.assertIn("stury-0.4.0.dist-info/RECORD", names)
                    self.assertIn("stury-0.4.0.dist-info/licenses/LICENSE", names)
                    self.assertIn("stury-0.4.0.dist-info/licenses/THIRD_PARTY_NOTICES", names)

                    bin_mode = (zf.getinfo(bin_entry).external_attr >> 16) & 0o777
                    self.assertEqual(bin_mode, 0o755)

                    wheel_meta = zf.read("stury-0.4.0.dist-info/WHEEL").decode("utf-8")
                    expected_tag = whl.stem.split("py3-none-", 1)[1]
                    self.assertIn(f"Tag: py3-none-{expected_tag}\n", wheel_meta)

                    meta = zf.read("stury-0.4.0.dist-info/METADATA").decode("utf-8")
                    self.assertIn("Version: 0.4.0", meta)
                    self.assertIn(f"Summary: {packages.SUMMARY}", meta)
                    self.assertIn(
                        f'srcset="https://raw.githubusercontent.com/{packages.REPOSITORY}/v0.4.0/playground/header.png"',
                        meta,
                    )
                    self.assertIn(
                        f'src="https://raw.githubusercontent.com/{packages.REPOSITORY}/v0.4.0/playground/header-light.png"',
                        meta,
                    )
                    self.assertIn(
                        f"https://raw.githubusercontent.com/{packages.REPOSITORY}/v0.4.0/docs/logo.png",
                        meta,
                    )
                    self.assertIn(
                        f"https://github.com/{packages.REPOSITORY}/blob/v0.4.0/docs/cli.md#flags",
                        meta,
                    )
                    self.assertIn("[upstream](https://example.com)", meta)
                    self.assertIn("[anchor](#top)", meta)

                    record = zf.read("stury-0.4.0.dist-info/RECORD").decode("utf-8").splitlines()
                    for line in record:
                        entry_name, digest, size = line.split(",")
                        if entry_name.endswith("/RECORD"):
                            self.assertEqual((digest, size), ("", ""))
                        else:
                            body = zf.read(entry_name)
                            self.assertEqual(digest, packages.record_hash(body))
                            self.assertEqual(int(size), len(body))

            # Deterministic output across repeated runs.
            with contextlib.redirect_stdout(io.StringIO()):
                packages.main(["wheels", str(dist), str(out2)])
            for name in built:
                self.assertEqual((out1 / name).read_bytes(), (out2 / name).read_bytes())

    def test_musl_wheel_rejects_glibc_linked_binary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            out = Path(tmp) / "wheels"
            dist.mkdir()
            write_tar_gz(dist, "stury-0.4.0-linux-amd64-musl", make_release_files("stury", make_elf(("2.35",)), "0.4.0"))
            with self.assertRaises(ValueError):
                packages.main(["wheels", str(dist), str(out)])

    def test_formula_end_to_end_ignores_musl_and_handles_macos_versions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            shas = populate_dist(dist, version="0.4.0", macos_major=15, macos_minor=0, include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["formula", str(dist)])
            rb = buf.getvalue()
            self.assertIn("class Stury < Formula", rb)
            self.assertIn(f'desc "{packages.DESC}"', rb)
            self.assertIn('version "0.4.0"', rb)
            self.assertIn("depends_on macos: :sequoia", rb)
            for target in ("darwin-arm64", "darwin-amd64", "linux-arm64", "linux-amd64"):
                self.assertIn(shas[target], rb)
                self.assertIn(f"stury-0.4.0-{target}.tar.gz", rb)
            # Musl tarballs must not overwrite glibc entries in the Homebrew formula.
            self.assertNotIn("-musl.tar.gz", rb)
            self.assertIn('bin.install "stury"', rb)
            self.assertIn('man1.install "docs/stury.1"', rb)
            self.assertIn('prefix.install "LICENSE", "THIRD_PARTY_NOTICES"', rb)

        # macOS 26 (tahoe) and forward-compat 27/28 handling.
        for major, want_symbol in ((26, "tahoe"), (27, "tahoe"), (28, "tahoe")):
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                populate_dist(dist, version="0.4.0", macos_major=major, macos_minor=0, include_musl=False)
                rb = packages.formula(packages.archives(str(dist)))
                self.assertIn(f"depends_on macos: :{want_symbol}", rb)

        # Unknown macOS major fails cleanly.
        with self.assertRaises(SystemExit):
            packages.macos_formula_name(99)

    def test_nfpm_config_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "nfpm"
            dist.mkdir()
            populate_dist(dist, version="0.4.0", include_musl=True)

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
            self.assertIn('version: "0.4.0"', deb_amd64)
            self.assertIn('"libc6 (>= 2.35)"', deb_amd64)
            self.assertIn('dst: "/usr/bin/stury"', deb_amd64)
            self.assertIn('dst: "/usr/share/man/man1/stury.1"', deb_amd64)
            self.assertIn('dst: "/usr/share/licenses/stury/LICENSE"', deb_amd64)
            self.assertIn('dst: "/usr/share/licenses/stury/THIRD_PARTY_NOTICES"', deb_amd64)

            rpm_arm64 = (out / "nfpm-rpm-arm64.yaml").read_text(encoding="utf-8")
            self.assertIn('arch: "arm64"', rpm_arm64)
            self.assertIn('"glibc >= 2.35"', rpm_arm64)

            apk_amd64 = (out / "nfpm-apk-amd64.yaml").read_text(encoding="utf-8")
            self.assertIn("depends: []", apk_amd64)
            self.assertIn("/stage/linux-amd64-musl/stury", apk_amd64)

            # Verify staged files exist with proper permissions.
            for stage_name in ("linux-amd64", "linux-arm64", "linux-amd64-musl", "linux-arm64-musl"):
                staged_bin = out / "stage" / stage_name / "stury"
                self.assertTrue(staged_bin.is_file())
                self.assertEqual(stat.S_IMODE(staged_bin.stat().st_mode), 0o755)
                self.assertTrue((out / "stage" / stage_name / "docs" / "stury.1").is_file())
                self.assertTrue((out / "stage" / stage_name / "LICENSE").is_file())

        # Missing musl archives should fail cleanly for nfpm.
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            populate_dist(dist, version="0.4.0", include_musl=False)
            with self.assertRaises(SystemExit):
                packages.write_nfpm(packages.archives(str(dist)), str(Path(tmp) / "nfpm"))

    def test_pkgbuild_and_srcinfo_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "aur"
            dist.mkdir()
            shas = populate_dist(dist, version="0.4.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["pkgbuild", str(dist), str(out)])

            pkgbuild = (out / "PKGBUILD").read_text(encoding="utf-8")
            srcinfo = (out / ".SRCINFO").read_text(encoding="utf-8")

            self.assertIn("pkgname=stury-bin", pkgbuild)
            self.assertIn("pkgver=0.4.0", pkgbuild)
            self.assertIn("arch=('x86_64' 'aarch64')", pkgbuild)
            self.assertIn("provides=('stury')", pkgbuild)
            self.assertIn("conflicts=('stury')", pkgbuild)
            self.assertIn(f"sha256sums_x86_64=('{shas['linux-amd64']}')", pkgbuild)
            self.assertIn(f"sha256sums_aarch64=('{shas['linux-arm64']}')", pkgbuild)
            self.assertIn('install -Dm755 "${_dir}/stury" "${pkgdir}/usr/bin/stury"', pkgbuild)
            self.assertIn('install -Dm644 "${_dir}/docs/stury.1" "${pkgdir}/usr/share/man/man1/stury.1"', pkgbuild)

            self.assertIn("pkgbase = stury-bin", srcinfo)
            self.assertIn("\tpkgver = 0.4.0", srcinfo)
            self.assertIn(f"\tsha256sums_x86_64 = {shas['linux-amd64']}", srcinfo)
            self.assertIn(f"\tsha256sums_aarch64 = {shas['linux-arm64']}", srcinfo)
            self.assertTrue(srcinfo.endswith("\npkgname = stury-bin\n"))

    def test_scoop_manifest_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            shas = populate_dist(dist, version="0.4.0", include_musl=True)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                packages.main(["scoop", str(dist)])

            manifest = json.loads(buf.getvalue())
            self.assertEqual(manifest["version"], "0.4.0")
            self.assertEqual(manifest["license"], "MIT")
            self.assertEqual(manifest["bin"], "stury.exe")
            self.assertEqual(manifest["checkver"], "github")
            arch64 = manifest["architecture"]["64bit"]
            self.assertEqual(
                arch64["url"],
                f"https://github.com/{packages.REPOSITORY}/releases/download/v0.4.0/stury-0.4.0-windows-amd64.zip",
            )
            self.assertEqual(arch64["hash"], shas["windows-amd64"])
            self.assertEqual(arch64["extract_dir"], "stury-0.4.0-windows-amd64")
            auto64 = manifest["autoupdate"]["architecture"]["64bit"]
            self.assertEqual(auto64["hash"]["url"], "$url.sha256")
            self.assertIn("$version", auto64["url"])

    def test_winget_manifests_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dist = root / "dist"
            out = root / "winget"
            dist.mkdir()
            shas = populate_dist(dist, version="0.4.0", include_musl=True)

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
            self.assertIn("PackageVersion: 0.4.0", ver_text)
            self.assertIn("ManifestType: version", ver_text)
            self.assertIn("ManifestVersion: 1.6.0", ver_text)

            inst_text = inst_file.read_text(encoding="utf-8")
            self.assertIn("winget-manifest.installer.1.6.0.schema.json", inst_text)
            self.assertIn("InstallerType: zip", inst_text)
            self.assertIn("NestedInstallerType: portable", inst_text)
            self.assertIn("RelativeFilePath: stury-0.4.0-windows-amd64\\stury.exe", inst_text)
            self.assertIn("PortableCommandAlias: stury", inst_text)
            self.assertIn("Architecture: x64", inst_text)
            self.assertIn(f"InstallerSha256: {shas['windows-amd64'].upper()}", inst_text)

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
            write_tar_gz(dist, "stury-0.4.0-linux-amd64", make_release_files("stury", make_elf(), "0.4.0"))
            found = packages.archives(str(dist))
            with self.assertRaises(SystemExit):
                packages.formula(found)
            with self.assertRaises(SystemExit):
                packages.render_pkgbuild(found)
            with self.assertRaises(SystemExit):
                packages.scoop_manifest(found)
            with self.assertRaises(SystemExit):
                packages.render_winget_manifests(found)

            write_tar_gz(dist, "stury-0.5.0-linux-arm64", make_release_files("stury", make_elf(), "0.5.0"))
            with self.assertRaises(SystemExit):
                packages.archives(str(dist))

    def test_corrupt_or_mismatched_sha256_sidecar_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            archive, digest = write_tar_gz(dist, "stury-0.4.0-linux-amd64", make_release_files("stury", make_elf(), "0.4.0"))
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


if __name__ == "__main__":
    unittest.main()
