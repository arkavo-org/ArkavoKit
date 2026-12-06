"""Checks on how the runner hands TSA anchors to c2patool.

  python3 -m unittest discover -s scripts/c2pa-conformance/tests
"""
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import run_conformance as rc  # noqa: E402

TSA_PEM = "-----BEGIN CERTIFICATE-----\nTSA\n-----END CERTIFICATE-----\n"


class TSASettingsTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.tsa = self.dir / "tsa.pem"
        self.tsa.write_text(TSA_PEM)

    def test_c2patool_0_29_gets_the_tsa_list_as_its_own_trust_kind(self):
        environ = {}
        note = rc.use_tsa_settings(self.tsa, self.dir, (0, 29, 0), environ)
        settings = json.loads(Path(environ["C2PATOOL_SETTINGS"]).read_text())
        self.assertEqual(settings["trust"]["anchors"], [{"trust_anchors": TSA_PEM, "trust_kind": "tsa"}])
        self.assertTrue(settings["verify"]["verify_timestamp_trust"])
        self.assertIn('trust_kind "tsa"', note)

    def test_an_unknown_version_gets_the_settings_too(self):
        environ = {}
        rc.use_tsa_settings(self.tsa, self.dir, None, environ)
        self.assertIn("C2PATOOL_SETTINGS", environ)

    def test_c2patool_0_27_keeps_one_joined_anchor_set(self):
        environ = {}
        note = rc.use_tsa_settings(self.tsa, self.dir, (0, 27, 22), environ)
        self.assertEqual(environ, {})
        self.assertIn("0.27.22", note)

    def test_settings_the_caller_set_are_left_alone(self):
        environ = {"C2PATOOL_SETTINGS": "/somewhere/c2pa.toml"}
        note = rc.use_tsa_settings(self.tsa, self.dir, (0, 29, 0), environ)
        self.assertEqual(environ, {"C2PATOOL_SETTINGS": "/somewhere/c2pa.toml"})
        self.assertIn("not replaced", note)

    def test_no_tsa_anchors_changes_nothing(self):
        environ = {}
        self.assertIsNone(rc.use_tsa_settings(None, self.dir, (0, 29, 0), environ))
        self.assertEqual(environ, {})


class C2patoolVersionTests(unittest.TestCase):
    def run_with(self, stdout):
        real = rc.subprocess.run
        rc.subprocess.run = lambda *a, **k: rc.subprocess.CompletedProcess(a, 0, stdout, "")
        try:
            return rc.c2patool_version()
        finally:
            rc.subprocess.run = real

    def test_the_version_line_is_parsed(self):
        self.assertEqual(self.run_with("c2patool 0.29.0\n"), (0, 29, 0))

    def test_output_without_a_version_is_none(self):
        self.assertIsNone(self.run_with("something else\n"))


if __name__ == "__main__":
    unittest.main()
