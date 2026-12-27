"""Exercise per-checkout output links and safe migration in disposable trees."""
import errno
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "vendor/raven/cli"))
import build_paths
from build_paths import active_home, checkout_dir, configured_dir, prepare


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

    def test_pinned_sources(self):
        """Raven comes only from the submodule: nothing of it is tracked, and the links lead there."""
        checkout = Path(__file__).resolve().parents[1]
        self.assertTrue((checkout / "vendor/raven/cli/main.odin").is_file())
        self.assertFalse(os.path.lexists(checkout / "cli"))
        links = {"ir": "vendor/raven/ir", "quint-odin": "vendor/raven/quint-odin"}
        links |= {f"lean-odin/{n}": f"../vendor/raven/lean-odin/{n}"
                  for n in ("Audit.lean", "audit_axioms.py", "bindings.py", "runtime.c")}
        for link, target in links.items():
            with self.subTest(link=link):
                self.assertEqual(os.readlink(checkout / link), target)
                self.assertTrue((checkout / link).exists())
        tracked = subprocess.run(["git", "ls-files", "--", *links], cwd=checkout, check=True, capture_output=True, text=True)
        self.assertEqual(tracked.stdout, "")

    def test_unconfigured_local_output_is_preserved(self):
        self.local.mkdir()
        (self.local / "sentinel").write_text("keep")
        home = self.root / "home"
        with patch.dict(os.environ, {"HOME": str(home), "XDG_CONFIG_HOME": str(home / "config"),
                                     "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            prepare(self.project)
            self.assertFalse(self.local.is_symlink())
            self.assertEqual(active_home(self.project), self.local)
            self.assertEqual((self.local / "sentinel").read_text(), "keep")
            self.assertFalse(target.exists())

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
            if hasattr(os, "mkfifo"):
                os.mkfifo(p / "fifo")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        self.assertFalse(self.local.is_symlink())
        prepare(self.project, self.root, migrate=True)
        prepare(self.project, self.root, migrate=True)
        for name in (".raven", "_apalache-out"):
            p = self.project / name
            self.assertTrue(p.is_symlink())
            self.assertTrue((p / "ref").is_symlink())
            self.assertEqual((p / "ref").read_text(), name)
            if hasattr(os, "mkfifo"):
                self.assertTrue((p / "fifo").is_fifo())

    def test_explicit_config_rejects_local_output_without_mutation(self):
        config = self.root / "config/raven/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f'[build]\nbuild-dir = "{self.root}/outputs"\n')
        self.local.mkdir()
        (self.local / "sentinel").write_text("keep")
        with patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config.parent.parent),
                                      "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            with self.assertRaisesRegex(ValueError, "conflicts"):
                prepare(self.project)
            self.assertEqual(active_home(self.project), self.local)
            self.assertFalse(target.exists())
            self.assertEqual((self.local / "sentinel").read_text(), "keep")

    def test_explicit_live_setup_is_idempotent(self):
        config = self.root / "config/raven/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f'[build]\nbuild-dir = "{self.root}/outputs"\n')
        with patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config.parent.parent),
                                     "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            self.assertEqual(active_home(self.project), target)
            self.assertFalse(target.exists())
            self.assertFalse(self.local.exists())
            prepare(self.project)
            (self.local / "sentinel").write_text("keep")
            (self.project / "_apalache-out" / "sentinel").write_text("paired")
            prepare(self.project)
            self.assertEqual(active_home(self.project), target)
            self.assertEqual((self.local / "sentinel").read_text(), "keep")
            self.assertEqual((self.project / "_apalache-out" / "sentinel").read_text(), "paired")

    def test_move(self):
        self.check_move()

    def test_cross_volume(self):
        rename = build_paths.rename_exclusive
        calls = []

        def cross_volume(src, dst):
            if src.name == "output" and src.parent.parent == self.project and dst.is_relative_to(self.root):
                calls.append(src)
                raise OSError(errno.EXDEV, "different device")
            return rename(src, dst)

        with patch.object(build_paths, "rename_exclusive", cross_volume):
            self.check_move()
        self.assertEqual(len(calls), 2)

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
        (custom / "sentinel").write_text("keep")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        self.assertTrue(self.local.is_symlink())
        self.assertEqual(self.local.resolve(), custom)
        self.assertEqual((custom / "sentinel").read_text(), "keep")
        self.assertFalse(os.path.lexists(self.project / "_apalache-out"))
        self.assertFalse(self.target.exists())
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        self.assertEqual(self.local.resolve(), custom)


if __name__ == "__main__":
    unittest.main()
