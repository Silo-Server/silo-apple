#!/usr/bin/env python3
"""Tests for the generated Auger catalog branding step."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/brand-catalog"
CATALOG_PATHS = [
    Path("iosApp/iosApp/Localizable.xcstrings"),
    Path("iosApp/InfoPlist/iOS/InfoPlist.xcstrings"),
    Path("iosApp/InfoPlist/tvOS/InfoPlist.xcstrings"),
    Path("iosApp/InfoPlist/macOS/InfoPlist.xcstrings"),
    Path("iosApp/iosApp/Info.plist"),
    Path("iosApp/iosApp/tvOS-Info.plist"),
    Path("iosApp/macOS-Info.plist"),
]


class BrandCatalogTests(unittest.TestCase):
    def copy_fixture(self, root: Path) -> None:
        for relative in CATALOG_PATHS:
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, destination)
        destination = root / "scripts/brand-catalog"
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT, destination)

    def run_script(self, root: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["python3", "-I", str(root / "scripts/brand-catalog"), "--root", str(root), *arguments],
            text=True,
            capture_output=True,
            check=False,
        )

    def test_generation_is_idempotent_and_keeps_server_names(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.copy_fixture(root)
            result = self.run_script(root)
            self.assertEqual(result.returncode, 0, result.stderr)

            catalog = json.loads((root / CATALOG_PATHS[0]).read_text())["strings"]
            self.assertIn("Auger", catalog["account.error.removeServerFailed"]["localizations"]["en"]["stringUnit"]["value"])
            self.assertEqual(
                catalog["detail.remoteControl"]["localizations"]["en"]["stringUnit"]["value"],
                "Silo Control",
            )
            self.assertIn("Silo server", catalog["diagnostics.disclosure.selfHosted"]["localizations"]["en"]["stringUnit"]["value"])

            info = json.loads((root / CATALOG_PATHS[1]).read_text())["strings"]
            self.assertEqual(
                info["NSCameraUsageDescription"]["localizations"]["en"]["stringUnit"]["value"],
                "Auger uses your camera to scan a server invitation or pair a TV.",
            )
            mixed = info["NSLocalNetworkUsageDescription"]["localizations"]["en"]["stringUnit"]["value"]
            self.assertEqual(mixed, "Auger uses your local network to find Silo servers, and to set up, find, and control Auger on your TV.")
            self.assertIn("Auger", info["NSLocalNetworkUsageDescription"]["localizations"]["ar"]["stringUnit"]["value"])

            snapshots = {path: (root / path).read_bytes() for path in CATALOG_PATHS}
            self.assertEqual(self.run_script(root, "--check").returncode, 0)
            self.assertEqual(self.run_script(root).returncode, 0)
            for path, snapshot in snapshots.items():
                self.assertEqual((root / path).read_bytes(), snapshot, path)

    def test_local_network_prompt_keeps_the_server_name_in_every_language(self) -> None:
        # Names in order: the app, the server, then the app on the TV. Hindi opens with the server.
        for path in CATALOG_PATHS[1:4]:
            entry = json.loads((ROOT / path).read_text())["strings"]["NSLocalNetworkUsageDescription"]
            for language, localization in entry["localizations"].items():
                text = localization["stringUnit"]["value"]
                names = re.findall("Auger|Silo", text)
                expected = ["Auger", "Silo", "Auger"][:len(names)]
                if language == "hi":
                    expected = ["Silo", "Auger", "Auger"][:len(names)]
                self.assertEqual(names, expected, f"{path} {language}: {text}")

    def test_server_and_phone_app_text_keeps_silo(self) -> None:
        strings = json.loads((ROOT / CATALOG_PATHS[0]).read_text())["strings"]
        english = lambda key: strings[key]["localizations"]["en"]["stringUnit"]["value"]
        self.assertEqual(english("settings.general.posterSyncUpgradeTv"), "Update this Silo server to use synced interface settings.")
        self.assertIn("Silo mobile app", english("profiles.error.passwordReset"))
        self.assertIn("Have Silo on your phone?", english("tvSignIn.nearbyHint"))
        self.assertIn("Auger is not affiliated", english("settings.about.trademarkNotice"))

    def test_unclassified_english_entry_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.copy_fixture(root)
            path = root / CATALOG_PATHS[0]
            data = json.loads(path.read_text())
            data["strings"]["test.unclassified"] = {
                "localizations": {"en": {"stringUnit": {"value": "Silo changed this"}}}
            }
            path.write_text(json.dumps(data))
            result = self.run_script(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unclassified English Silo entry: test.unclassified", result.stderr)

    def test_app_entry_that_lost_silo_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.copy_fixture(root)
            path = root / CATALOG_PATHS[0]
            data = json.loads(path.read_text())
            data["strings"]["account.error.removeServerFailed"]["localizations"]["en"]["stringUnit"]["value"] = "The server could not be removed."
            path.write_text(json.dumps(data))
            result = self.run_script(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("account.error.removeServerFailed", result.stderr)


if __name__ == "__main__":
    unittest.main()
