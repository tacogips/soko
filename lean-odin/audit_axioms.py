"""Lean-side audits, run through the real Lean elaborator and kernel.

  python audit_axioms.py axioms FILE            fail unless every declaration of FILE
                                                depends only on propext, Classical.choice,
                                                Quot.sound (no sorryAx, custom axiom,
                                                Lean.ofReduceBool, Lean.trustCompiler),
                                                the kernel accepts every declaration again,
                                                and no code-replacing attribute is used
  python audit_axioms.py defs FILE              the same audit for a module of definitions
                                                (an extraction): no theorem is required
  python audit_axioms.py exports FILE OUT.json  write the elaborated type of every
                                                @[export] declaration (second ABI source)

Isolation. FILE is never modified and nothing is appended to it. Its text is
compiled on its own to an .olean (so it cannot see or shadow the audit code,
open a namespace for it, or print the audit's result). A separate audit
program (Audit.lean, next to this script, never influenced by FILE) then
  1. reads the module data and imports the module (initializers are not run),
  2. replays every declaration of the module through the kernel, so a
     declaration added with `debug.skipKernelTC` is rejected,
  3. checks every declaration, internal and private ones included,
  4. reports through a result file that the audit program writes after the
     user's code has finished; stdout is never parsed.
`@[implemented_by]`, `@[extern]` and `@[csimp]` change which code runs
without changing what is proved, so they are rejected. `partial def` is
accepted (an opaque constant, nothing can be proved about its body).
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile

AUDIT_SOURCE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "Audit.lean")


def fail(message):
    print("audit: " + message, file=sys.stderr)
    sys.exit(1)


def run_audit(file, mode):
    """Compile FILE alone, then run the audit program over the resulting olean.
    Returns the parsed result file written by the audit program."""
    os.makedirs(".raven/audit", exist_ok=True)
    directory = os.path.abspath(tempfile.mkdtemp(prefix="run.", dir=".raven/audit"))
    try:
        module = "RavenAudited"
        src = os.path.join(directory, module + ".lean")
        olean = os.path.join(directory, module + ".olean")
        audit_file = os.path.join(directory, "Audit.lean")
        result = os.path.join(directory, "result.json")
        shutil.copyfile(file, src)
        shutil.copyfile(AUDIT_SOURCE, audit_file)
        env = dict(os.environ)
        env["LEAN_PATH"] = os.pathsep.join(p for p in [directory, os.environ.get("LEAN_PATH")] if p)
        compiled = subprocess.run(
            ["lean", "-DwarningAsError=true", "--root=" + directory, "-o", olean, src],
            capture_output=True, text=True, env=env,
        )
        if compiled.returncode != 0 or not os.path.exists(olean):
            fail("Lean failed while compiling " + file + ":\n" + (compiled.stdout or "") + (compiled.stderr or ""))
        ran = subprocess.run(
            ["lean", "--run", audit_file, mode, olean, module, result],
            capture_output=True, text=True, env=env,
        )
        if ran.returncode != 0 or not os.path.exists(result):
            fail("Lean failed while auditing " + file + ":\n" + (ran.stdout or "") + (ran.stderr or ""))
        with open(result, encoding="utf-8") as f:
            return json.load(f)
    finally:
        shutil.rmtree(directory, ignore_errors=True)


def main(argv):
    mode = argv[0] if len(argv) > 0 else None
    file = argv[1] if len(argv) > 1 else None
    out_file = argv[2] if len(argv) > 2 else None
    if not file:
        fail("usage: audit_axioms.py axioms FILE | defs FILE | exports FILE OUT.json")

    if mode == "axioms":
        r = run_audit(file, mode)
        if r["problems"]:
            fail("axiom audit failed:\n  " + "\n  ".join(r["problems"]))
        if r["theorems"] == 0:
            fail(file + " declares no theorems; nothing is proved")
        print(f"axiom audit ok: {file} ({r['declarations']} declarations, {r['theorems']} theorems, only propext/Classical.choice/Quot.sound)")
    elif mode == "defs":
        r = run_audit(file, mode)
        if r["problems"]:
            fail("definition audit failed:\n  " + "\n  ".join(r["problems"]))
        print(f"definition audit ok: {file} ({r['declarations']} declarations, only propext/Classical.choice/Quot.sound)")
    elif mode == "exports":
        if not out_file:
            fail("exports needs OUT.json")
        r = run_audit(file, mode)
        if r["problems"]:
            fail("export audit failed:\n  " + "\n  ".join(r["problems"]))
        with open(out_file, "w", encoding="utf-8") as f:
            f.write(json.dumps(r["exports"], indent=2, ensure_ascii=False) + "\n")
    else:
        fail("unknown mode " + str(mode))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
