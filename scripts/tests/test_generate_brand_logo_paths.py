"""Exercise the build tool without invoking SwiftPM or Foundation atomic writes."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class GenerateBrandLogoPathsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.tool = Path(cls.build.name) / "GenerateBrandLogoPathsTool"
        subprocess.run([
            "swiftc", "-module-cache-path", str(Path(cls.build.name) / "modules"),
            str(ROOT / "Tools/GenerateBrandLogoPaths/main.swift"), "-o", str(cls.tool),
        ], check=True, timeout=120)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def test_exact_output_and_unchanged_file_is_not_rewritten(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            svg = root / "fixture.svg"
            svg.write_text('<svg viewBox="0 0 24 24"><path d="M0 0L24 24"/></svg>')
            output = root / "BrandLogoPaths.swift"
            command = [str(self.tool), str(output), str(svg)]
            subprocess.run(command, check=True, timeout=30)
            expected = (
                "// Generated from Resources/BrandLogos; edit the SVG sources.\n"
                "enum BrandLogoPaths {\n    static let data: [String: String] = [\n"
                '        "fixture": "M0 0L24 24"\n'
                "    ]\n    static let viewBoxes: [String: [Double]] = [\n"
                '        "fixture": [0.0, 0.0, 24.0, 24.0]\n'
                "    ]\n}\n"
            ).encode("utf-8")
            self.assertEqual(output.read_bytes(), expected)
            os.utime(output, ns=(1_000_000_000, 1_000_000_000))
            before = output.stat()
            subprocess.run(command, check=True, timeout=30)
            self.assertEqual(output.stat().st_mtime_ns, before.st_mtime_ns)
            self.assertEqual(output.read_bytes(), expected)

            # A shorter replacement must overwrite and truncate the old contents.
            svg.write_text('<svg viewBox="0 0 24 24"><path d="M0 0"/></svg>')
            subprocess.run(command, check=True, timeout=30)
            self.assertEqual(output.read_bytes(), expected.replace(b"M0 0L24 24", b"M0 0"))


if __name__ == "__main__":
    unittest.main()
