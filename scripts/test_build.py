import bz2
from contextlib import redirect_stdout
import gzip
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from build import INDEXES, changes_of, checksums, parse_control, populate

BASE = "https://example.github.io/cydia-repo"


class BuildTests(unittest.TestCase):
    def make_deb(self, root, package, architecture, rootless):
        tree = root / package
        control = tree / "DEBIAN"
        control.mkdir(parents=True)
        payload = tree / ("var/jb/usr/share" if rootless else "Applications")
        payload.mkdir(parents=True)
        (payload / "fixture.txt").write_text("test data only")
        (control / "control").write_text(
            f"Package: {package}\nName: Fixture\nVersion: 1.0\nArchitecture: {architecture}\n"
            "Maintainer: Test\nSection: Games\nDescription: Fixture\n second line\n"
        )
        out = root / f"{package}.deb"
        subprocess.run(["dpkg-deb", "--root-owner-group", "-Zgzip", "--build", tree, out],
                       stdout=subprocess.PIPE, check=True)
        return out

    def test_channels_compression_hashes_and_reproducibility(self):
        with tempfile.TemporaryDirectory() as location, redirect_stdout(io.StringIO()):
            root = Path(location)
            old = self.make_deb(root, "org.fixture.arm", "iphoneos-arm", False)
            new = self.make_deb(root, "org.fixture.arm64", "iphoneos-arm64", True)
            config = {
                "repositories": [
                    {"repo": "sample/game", "packages": [
                        {"asset": old.name, "channel": "rootful", "architecture": "iphoneos-arm",
                         "min_ios": "9.0", "cpu": "armv7"},
                        {"asset": new.name, "channel": "rootless", "architecture": "iphoneos-arm64",
                         "min_ios": "15.0", "cpu": "arm64"},
                    ]}
                ]
            }
            output, duplicate = root / "site", root / "repeat"
            output.mkdir()
            duplicate.mkdir()
            populate(config, BASE, output, {"sample/game": root})
            populate(config, BASE, duplicate, {"sample/game": root})
            for channel, package in (("rootful", old), ("rootless", new)):
                directory = output / channel
                raw = (directory / "Packages").read_bytes()
                self.assertEqual(raw, gzip.decompress((directory / "Packages.gz").read_bytes()))
                self.assertEqual(raw, bz2.decompress((directory / "Packages.bz2").read_bytes()))
                self.assertEqual(raw.count(b"Package: "), 1)
                fields = parse_control(raw.decode())
                self.assertEqual(fields["SHA256"], checksums(package, ["sha256"])["sha256"])
                self.assertEqual((directory / fields["Filename"]).read_bytes(), package.read_bytes())
                address = fields["Depiction"].removeprefix(f"{BASE}/")
                self.assertIn("second line", (output / address).read_text())
                sileo = json.loads((output / fields["SileoDepiction"].removeprefix(f"{BASE}/")).read_text())
                self.assertEqual([tab["tabname"] for tab in sileo["tabs"]], ["Opis"])
                release = (directory / "Release").read_text()
                for name in INDEXES:
                    for algo, digest in checksums(directory / name, ["md5", "sha1", "sha256", "sha512"]).items():
                        self.assertIn(digest, release, algo)
                for name in (*INDEXES, "Release"):
                    self.assertEqual((directory / name).read_bytes(), (duplicate / channel / name).read_bytes())

    def test_changelog_leaves_out_files_and_addresses(self):
        body = "Nowości: Dwie gry.\n\nCo się zmieniło:\n- Pierwsza\n- Druga\n\nplik.deb: iOS 9"
        self.assertEqual(changes_of(body), "Nowości: Dwie gry.\n\nCo się zmieniło:\n- Pierwsza\n- Druga")
        self.assertEqual(changes_of("Pierwszy akapit\n\nDrugi"), "Pierwszy akapit")
        self.assertEqual(changes_of(None), "")

    def test_payload_cannot_be_mislabelled_rootless(self):
        with tempfile.TemporaryDirectory() as location:
            root = Path(location)
            package = self.make_deb(root, "org.fixture.wrong", "iphoneos-arm64", False)
            config = {"repositories": [{"repo": "sample/game", "packages": [
                {"asset": package.name, "channel": "rootless", "architecture": "iphoneos-arm64", "min_ios": "15.0"}
            ]}]}
            out = root / "site"
            out.mkdir()
            with self.assertRaises(ValueError):
                populate(config, BASE, out, {"sample/game": root})


if __name__ == "__main__":
    unittest.main()
