"""构建前检查每个目标的版本格式及统一的产物标识。"""

import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from build_metadata import metadata


class BuildMetadataTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.project = Path(directory.name) / "project.pbxproj"

    def test_consistent_versions_and_run_number(self):
        self.project.write_text(
            'MARKETING_VERSION = 2.2.0;\nMARKETING_VERSION = "2.2.0";\n',
            encoding="utf-8-sig",
        )
        result = metadata(self.project, "400")
        self.assertEqual(result["APP_VERSION"], "2.2.0")
        self.assertEqual(result["BUILD_NUMBER"], "400")
        self.assertEqual(result["BUILD_LABEL"], "v2.2.0(400)")
        self.assertEqual(result["IPA_PATH"], "artifacts/Yomink-v2.2.0(400)-unsigned.ipa")
        self.assertEqual(result["SYMBOLS_PATH"], "artifacts/Yomink-v2.2.0(400).dSYM.zip")

    def test_rejects_any_malformed_or_different_target(self):
        for value in ("2.2;", "2.2.0-beta;", "2.2.1;", "2.2.0", '"2.2.0;', ";"):
            with self.subTest(value=value):
                self.project.write_text(
                    f"MARKETING_VERSION = 2.2.0;\nMARKETING_VERSION = {value}\n",
                    encoding="utf-8",
                )
                with self.assertRaises(ValueError):
                    metadata(self.project, "400")

    def test_cli_only_writes_environment_lines_after_all_targets_pass(self):
        script = Path(__file__).with_name("build_metadata.py")
        for value in ("2.2.0", "2.2.0-beta"):
            with self.subTest(value=value):
                self.project.write_text(
                    f"MARKETING_VERSION = {value};\nMARKETING_VERSION = 2.2.0;\n",
                    encoding="utf-8",
                )
                result = subprocess.run(
                    [sys.executable, "-X", "utf8", script, "--project", self.project, "--build-number", "418"],
                    capture_output=True, encoding="utf-8",
                )
                if value == "2.2.0":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("BUILD_LABEL=v2.2.0(418)", result.stdout.splitlines())
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "")

    def test_rejects_missing_version_or_invalid_build_number(self):
        self.project.write_text("OTHER_MARKETING_VERSION = 2.2.0;\n", encoding="utf-8")
        with self.assertRaises(ValueError):
            metadata(self.project, "400")
        self.project.write_text("MARKETING_VERSION = 2.2.0;\n", encoding="utf-8")
        for number in ("", "0", "-1", "1.0", "01", "400-2"):
            with self.subTest(number=number), self.assertRaises(ValueError):
                metadata(self.project, number)


if __name__ == "__main__":
    unittest.main()
