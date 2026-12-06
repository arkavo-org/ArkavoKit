"""Tests for the optional c2pa-verify harness wiring in run_conformance.py.

  python3 -m unittest discover -s scripts/c2pa-conformance/tests
"""
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import run_conformance as rc  # noqa: E402


class HarnessCommandTests(unittest.TestCase):
    def test_build_command_with_all_conformance_inputs(self):
        cmd = rc.build_c2pa_verify_command(
            Path("/bin/c2pa-verify"),
            Path("/tmp/clip.mov"),
            Path("/tmp/out/asset.crjson.json"),
            trust_anchors=Path("/tmp/trust.pem"),
            tsa_anchors=Path("/tmp/tsa.pem"),
            validation_time="2026-10-25T17:30:00Z",
            server="https://arks.test",
        )
        self.assertEqual(
            cmd,
            [
                "/bin/c2pa-verify",
                "/tmp/clip.mov",
                "--out",
                "/tmp/out/asset.crjson.json",
                "--trust-anchors",
                "/tmp/trust.pem",
                "--tsa-anchors",
                "/tmp/tsa.pem",
                "--validation-time",
                "2026-10-25T17:30:00Z",
                "--server",
                "https://arks.test",
            ],
        )

    def test_make_crjson_with_harness_reads_written_crjson(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            stub = tmp_dir / "c2pa-verify-stub"
            stub.write_text(
                "#!/usr/bin/env python3\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "out.write_text(json.dumps({\n"
                "    'jsonGenerator': {'name': 'c2pa-verify-stub', 'version': '0.1'},\n"
                "    'manifests': [{'validationResults': {'success': [], 'informational': [], 'failure': []}}],\n"
                "    'args': args,\n"
                "}))\n"
            )
            os.chmod(stub, os.stat(stub).st_mode | stat.S_IEXEC)

            asset = tmp_dir / "signed.mov"
            asset.write_bytes(b"placeholder")
            trust = tmp_dir / "trust.pem"
            trust.write_text("TRUST")
            tsa = tmp_dir / "tsa.pem"
            tsa.write_text("TSA")
            out_dir = tmp_dir / "out"
            out_dir.mkdir()

            crjson_path, data = rc.make_crjson_with_harness(
                stub,
                asset,
                trust,
                tsa,
                "2026-10-25T17:30:00Z",
                "https://arks.test",
                out_dir,
            )
            self.assertEqual(crjson_path, out_dir / "asset.crjson.json")
            self.assertEqual(len(data["manifests"]), 1)
            self.assertIn("--trust-anchors", data["args"])
            self.assertIn("--tsa-anchors", data["args"])
            self.assertIn("--validation-time", data["args"])
            self.assertIn("2026-10-25T17:30:00Z", data["args"])
            self.assertIn("--server", data["args"])
            self.assertIn("https://arks.test", data["args"])

    def test_make_crjson_with_harness_fails_on_nonzero_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            stub = tmp_dir / "c2pa-verify-fail"
            stub.write_text("#!/bin/sh\necho 'boom' >&2\nexit 1\n")
            os.chmod(stub, os.stat(stub).st_mode | stat.S_IEXEC)

            asset = tmp_dir / "signed.mov"
            asset.write_bytes(b"placeholder")
            out_dir = tmp_dir / "out"
            out_dir.mkdir()

            with self.assertRaises(SystemExit) as ctx:
                rc.make_crjson_with_harness(stub, asset, None, None, None, None, out_dir)
            self.assertEqual(ctx.exception.code, 2)
            self.assertIn("boom", (out_dir / "c2pa-verify.stderr.txt").read_text())


if __name__ == "__main__":
    unittest.main()
