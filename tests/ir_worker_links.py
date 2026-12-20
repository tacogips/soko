"""Regression for IR worker invalidation through project-relative source links."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class WorkerLinks(unittest.TestCase):
    def test_linked_sources_invalidate_warm_worker(self):
        checkout = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory(prefix="ir-worker-links-") as tmp:
            root = Path(tmp)
            shutil.copytree(checkout / "ir", root / "ir", symlinks=False)
            (root / "cli").mkdir()
            shutil.copy2(checkout / "cli/build_paths.py", root / "cli/build_paths.py")
            (root / ".raven").mkdir()
            (root / "tools").mkdir()
            odin = root / "tools/odin"
            odin.write_text('''#!/bin/sh
if [ "$1" = version ]; then echo test-compiler; exit 0; fi
for arg do case "$arg" in -out:*) out=${arg#-out:};; esac; done
printf '#!/bin/sh\\nexit 0\\n' > "$out"
chmod +x "$out"
printf x >> .raven/build-count
''')
            odin.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = str(root / "tools") + os.pathsep + env.get("PATH", "")
            env.pop("RAVEN_BUILD_ROOT", None)
            env["HOME"] = str(root)
            env["XDG_CONFIG_HOME"] = str(root / "config")
            for relative in ("cmd/main.odin", "args/args.odin"):
                source = root / "ir" / relative
                target = root / (relative.replace("/", "-") + ".odin")
                source.rename(target)
                source.symlink_to(os.path.relpath(target, source.parent))
            def build():
                subprocess.run([str(checkout / "bin/raven-ir"), "build-worker"], cwd=root, env=env, check=True)
            build()
            build()
            self.assertEqual((root / ".raven/build-count").read_text(), "x")
            for relative in ("cmd/main.odin", "args/args.odin"):
                before = len((root / ".raven/build-count").read_text())
                source = root / "ir" / relative
                source.resolve().write_text(source.read_text() + "\n// changed\n")
                build()
                with self.subTest(source=relative):
                    self.assertEqual(len((root / ".raven/build-count").read_text()), before + 1)


if __name__ == "__main__":
    unittest.main()
