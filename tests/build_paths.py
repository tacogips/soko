"""Exercise per-checkout output links and safe migration in disposable trees."""
import errno
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from build_paths import checkout_dir, prepare


class BuildPaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="build paths ")
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        self.root = base / "external volume"
        self.project = base / "one" / "same"
        self.project.mkdir(parents=True)
        self.local = self.project / ".raven"
        self.target = checkout_dir(self.project, self.root)

    def test_checkout_identity(self):
        other = self.project.parents[1] / "two" / "same"
        other.mkdir(parents=True)
        alias = other.parent / "alias"
        alias.symlink_to(self.project)
        for project in (alias, other, self.project):
            prepare(project, self.root)
        digest = hashlib.sha256(os.fsencode(self.project)).hexdigest()[:16]
        self.assertEqual(self.local.resolve(), self.root / f"same-{digest}")
        self.assertEqual(checkout_dir(alias, self.root), self.target)
        self.assertNotEqual((other / ".raven").resolve(), self.target)
        self.assertEqual((alias / "_apalache-out").resolve(), self.target / "_apalache-out")

    def check_move(self):
        for name in (".raven", "_apalache-out"):
            p = self.project / name
            p.mkdir()
            (p / "old").write_text(name)
            (p / "ref").symlink_to("old")
        prepare(self.project, self.root)
        self.assertFalse(self.local.is_symlink())
        prepare(self.project, self.root, migrate=True)
        prepare(self.project, self.root, migrate=True)
        for name in (".raven", "_apalache-out"):
            p = self.project / name
            self.assertTrue(p.is_symlink())
            self.assertTrue((p / "ref").is_symlink())
            self.assertEqual((p / "ref").read_text(), name)

    def test_move(self):
        self.check_move()

    def test_cross_volume(self):
        rename = Path.rename

        def cross_volume(src, dst):
            if src.parent == self.project and dst.is_relative_to(self.root):
                raise OSError(errno.EXDEV, "different device")
            return rename(src, dst)

        with patch.object(Path, "rename", cross_volume):
            self.check_move()

    def test_nonempty_destination(self):
        self.local.mkdir()
        self.target.mkdir(parents=True)
        for p in (self.local, self.target):
            (p / "old").write_text(str(p))
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        for p in (self.local, self.target):
            self.assertEqual((p / "old").read_text(), str(p))

    def test_custom_link_and_invalid_inputs(self):
        self.local.write_text("preserve")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        self.assertEqual(self.local.read_text(), "preserve")
        self.local.unlink()
        with self.assertRaises(ValueError):
            prepare(self.project, self.local)
        custom = self.root / "custom"
        self.local.symlink_to(custom)
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        custom.mkdir(parents=True)
        prepare(self.project, self.root, migrate=True)
        self.assertEqual(self.local.resolve(), custom)


if __name__ == "__main__":
    unittest.main()
