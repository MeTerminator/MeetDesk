"""Regression checks for update identities. No private keys or TCC changes."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("sign_macos", Path(__file__).resolve().parents[1] / "tools/sign-macos.py")
signing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(signing)
TEAM = "A123456789"
CERT = f'Developer ID Application: Example, Inc. ({TEAM})'
SHA = 'A' * 40


class SigningTests(unittest.TestCase):
    def select(self, *, pinned="", certificates="", **env):
        with patch.dict(os.environ, env, clear=True), patch.object(signing.subprocess, "run") as run, \
                patch.object(signing, "output", return_value=certificates):
            run.return_value.stdout = pinned
            return signing.identity()

    def test_adhoc_requires_explicit_request(self):
        with self.assertRaises(SystemExit):
            self.select()
        self.assertEqual(self.select(MACOS_CODESIGN_IDENTITY="-"), ("-", None))

    def test_team_pin_and_renewal(self):
        old = f'1) {SHA} "{CERT}"'
        new = f'2) {"B"*40} "{CERT}"'
        self.assertEqual(self.select(pinned=TEAM, certificates=old), (SHA, TEAM))
        self.assertEqual(self.select(pinned=TEAM, certificates=new), ("B"*40, TEAM))
        with self.assertRaises(SystemExit):
            self.select(pinned=TEAM, certificates=old+'\n'+new)
        self.assertEqual(self.select(pinned=TEAM, certificates=old+'\n'+new,
                                     MACOS_CODESIGN_IDENTITY=SHA), (SHA, TEAM))
        with self.assertRaises(SystemExit):
            self.select(pinned=TEAM, certificates=old, MACOS_TEAM_ID="B123456789")
        with self.assertRaises(SystemExit):
            self.select(pinned=TEAM, certificates=old.replace("Developer ID Application", "Apple Development"))

    def test_reject_changed_or_hash_bound_identity_in_any_helper(self):
        app = Path("/Applications/MeetDesk.app")
        ids = {app / path: name for path, name in signing.TARGETS.items()}
        def display(*args):
            item = args[-1]
            name = ids[item]
            requirement = (f'identifier "{name}" and anchor apple generic and '
                           f'certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ '
                           f'and certificate leaf[subject.OU] = {TEAM}')
            if item == bad:
                requirement = 'cdhash H"' + '1'*40 + '"'
            return f'Identifier={name}\nTeamIdentifier={TEAM}\ndesignated => {requirement}'
        with patch.object(signing.subprocess, "run"), patch.object(signing, "output", side_effect=display):
            bad = None
            signing.verify(app, TEAM)
            for bad in ids:
                with self.subTest(item=bad), self.assertRaises(SystemExit):
                    signing.verify(app, TEAM)
            bad = None
            with self.assertRaises(SystemExit):
                signing.verify(app, "B123456789")
            ids[app / "Contents/MacOS/meetdesk-native"] = "meetdesk-native-random-uuid"
            with self.assertRaises(SystemExit):
                signing.verify(app, TEAM)

    def test_wrong_digest_does_not_mount(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(signing.subprocess, "run") as run:
            image = Path(tmp) / "staging.dmg"
            image.write_bytes(b"wrong file")
            with self.assertRaises(SystemExit):
                signing.from_dmg(image, "0"*64, Path(tmp))
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
