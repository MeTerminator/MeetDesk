"""Run with Python and pefile. No Windows privileges or wixl needed."""
from pathlib import Path
import hashlib
import runpy
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile
import xml.etree.ElementTree as ET


installer = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tools/package-windows-installer.py"))


class InstallerTests(unittest.TestCase):
    def test_hashes_are_ordered_by_role_not_zip_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "client.zip"
            roles = installer["VERIFIED_FILES"]
            markers = installer["INSTALL_INTERFACES"]
            files = {name: name.encode() + b"".join(markers.get(name, ()))
                     for name in (*roles, "meetdesk-maintenance.dll")}
            with ZipFile(archive, "w") as package:
                for name, contents in reversed(files.items()):
                    package.writestr("MeetDesk/" + name, contents)

            def inspect_wix(args, cwd, check):
                tree = ET.parse(cwd / "client.wxs")
                action = tree.find(".//{*}CustomAction[@Id='SetInstalledDigests']")
                self.assertEqual(action.get("Property"), "StartVerifiedInstalledService")
                self.assertEqual(action.get("Value"), "".join(
                    hashlib.sha256(files[name]).hexdigest() for name in roles) + "|[MeetDeskLaunchUser]")
                launch = tree.find(".//{*}CustomAction[@Id='SetLaunchUser']")
                self.assertEqual(launch.get("Property"), "MeetDeskLaunchUser")
                self.assertEqual(launch.get("Value"), "[UserSID]")
                sequence = tree.find(".//{*}Custom[@Action='SetLaunchUser']")
                self.assertEqual(sequence.text, 'NOT Installed AND NOT (REMOVE~="ALL")')
                self.assertLess(int(sequence.get("Sequence")), int(
                    tree.find(".//{*}Custom[@Action='SetInstalledDigests']").get("Sequence")))
                (cwd / "client.msi").touch()

            with patch("pefile.PE"), patch("subprocess.run", side_effect=inspect_wix):
                installer["build"](archive, "0.4.8", Path(tmp) / "test.msi")

    def test_reject_stale_components_before_wixl(self):
        for name, payload in (
            ("MeetDesk.exe", b"legacy"),
            ("meetdesk-devices.exe", b"driver only"),
            ("meetdesk-devices.exe", "--installed-logon".encode("utf-16le")),
            ("meetdesk-maintenance.dll", b"StartInstalledService"),
            ("meetdesk-rustdesk.exe", b"--run-as-system"),
            ("meetdesk-rustdesk.exe", b"MEETDESK_CAPTURE_PIPE MEETDESK_CAPTURE_HOST_PID --run-as-system"),
            ("meetdesk-rustdesk.exe", b"MEETDESK_CAPTURE_PIPE MEETDESK_CAPTURE_HOST_PID --run-as-system MeetDesk desktop helper health"),
            ("streaming/sunshine/meetdesk-sunshine.exe", b"MEETDESK_CAPTURE_PIPE"),
        ):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                archive = Path(tmp) / "client.zip"
                output = Path(tmp) / "client.msi"
                with ZipFile(archive, "w") as package:
                    package.writestr("MeetDesk/" + name, payload)
                with patch("subprocess.run") as compiler:
                    with self.assertRaisesRegex(ValueError, "Incompatible installed client component"):
                        installer["build"](archive, "0.4.7", output)
                    compiler.assert_not_called()
                self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
