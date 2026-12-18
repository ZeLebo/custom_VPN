import os
from pathlib import Path
import subprocess
import tempfile
import unittest


CHECK = Path(__file__).resolve().parents[1] / "check-bundle-paths.sh"


class BundlePathsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name, "Sample App.app")
        self.file = self.app / "Contents/MacOS/Sample"
        self.file.parent.mkdir(parents=True)

    def verify(self, clean, username="fixture-account"):
        result = subprocess.run(["sh", CHECK, self.app], capture_output=True,
                                env={**os.environ, "LOGNAME": username})
        self.assertEqual(result.returncode, 0 if clean else 1, result.stderr)
        self.assertNotIn(username.encode(), result.stdout + result.stderr)
        self.assertNotIn(os.fsencode(self.app), result.stdout + result.stderr)

    def test_encoded_strings_at_odd_offsets(self):
        for encoding in ("utf-8", "utf-16le", "utf-16be"):
            for text in ("/UsErS/Тест/dir", "/users/Test User/dir", "file:///Users/Sample%20User/dir",
                         "account FIXTURE-ACCOUNT", "/USERS/a/dir"):
                with self.subTest(encoding=encoding, text=text):
                    self.file.write_bytes(b"\xff" + text.encode(encoding) + b"\x00")
                    self.verify(False)

    def test_templates_and_longer_words(self):
        self.file.write_bytes(b"/Users/*/Library\0/Users/@lists@@ipset@runtime/bin/sh\0fixture-accounting")
        self.verify(True)

    def test_short_login(self):
        self.file.write_bytes(b"test run")
        self.verify(True, "test")
        self.file.write_bytes(b"login=test")
        self.verify(False, "test")

    def test_metadata(self):
        self.file.write_bytes(b"clean")
        subprocess.run(["/usr/bin/xattr", "-w", "com.apple.metadata:kMDItemWhereFroms",
                        "https://example.invalid/fixture-account", self.file], check=True)
        self.verify(False)

    def test_symlink_target(self):
        self.file.symlink_to("/users/Test User/unavailable")
        self.verify(False)


if __name__ == "__main__":
    unittest.main()
