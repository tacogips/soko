#!/usr/bin/env python3
"""Minimal failing-prefix shrinker for deterministic sequential ITF traces.

  shrink.py TRACE NEW_FILE [--runner BIN]

BIN defaults to $RAVEN_RUNNER_BIN, then .raven/replay. Any runner works that
takes trace paths, exits 0 on success, exits 1 on a step failure and prints
"<path> step <n> action <name> [kind <KIND>]" as the first diagnostic line
(the legacy replay runner and Driver-based runners both do).

Prefixes keep every top-level key (including #meta and vars). Each probe
runs twice and must produce the same verdict and diagnostic, otherwise the
failure is not deterministic and shrinking would be meaningless. The
shrinker fails closed if the trace passes, the runner crashes or exits
without a step diagnostic, or the minimal prefix does not fail at its last
state.

The trace is never re-serialized: a JSON round trip would round integers
above 2^53, repair duplicate keys and turn 5.0 into 5. A tiny scanner only
locates byte spans (top-level members, state elements); prefixes are built by
splicing the original text, so every kept byte is identical to the input.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.set_int_max_str_digits(0)

WS = " \t\n\r"
# JavaScript's \s, spelled out (Python's \s differs on \x1c-\x1f and ﻿).
JS_SPACE = "\t\n\v\f\r    -     　﻿"
TOKEN_RE = re.compile(r'[^' + JS_SPACE + r',\]}:"{\[]+')
DIAG_RE = re.compile(r"[^" + JS_SPACE + r"]+ step ([0-9]+) action ([^" + JS_SPACE + r"]+)(?: kind ([A-Za-z0-9_]+))?")
INT_RE = re.compile(r"-?[0-9]+")


class ShrinkError(Exception):
    pass


def main(argv):
    args = argv
    runner = os.environ.get("RAVEN_RUNNER_BIN") or ".raven/replay"
    positional = []
    i = 0
    while i < len(args):
        if args[i] == "--runner":
            i += 1
            runner = args[i] if i < len(args) else None
        else:
            positional.append(args[i])
        i += 1
    if len(positional) != 2 or not runner:
        print("usage: shrink.py TRACE NEW_FILE [--runner BIN]", file=sys.stderr)
        return 2
    inp, output = positional

    with open(inp, "rb") as fh:
        text = fh.read().decode("utf-8", errors="replace")
    n_text = len(text)

    def fail(msg):
        raise ShrinkError(f"Cannot shrink {inp}: {msg}")

    def at(i):
        return text[i] if 0 <= i < n_text else ""

    def skip_ws(i):
        while i < n_text and text[i] in WS:
            i += 1
        return i

    def scan_string(i):  # text[i] == '"'; returns index after the closing quote
        i += 1
        while i < n_text:
            if text[i] == "\\":
                i += 1
            elif text[i] == '"':
                return i + 1
            i += 1
        return fail("unterminated string")

    def scan_value(i, depth):  # returns index after the value
        if depth > 256:
            fail("nesting too deep")
        i = skip_ws(i)
        c = at(i)
        if c == '"':
            return scan_string(i)
        if c == "{" or c == "[":
            close = "}" if c == "{" else "]"
            i = skip_ws(i + 1)
            if at(i) == close:
                return i + 1
            while True:
                if c == "{":
                    if at(i) != '"':
                        fail("expected object key")
                    i = skip_ws(scan_string(i))
                    if at(i) != ":":
                        fail('expected ":"')
                    i += 1
                i = skip_ws(scan_value(i, depth + 1))
                if at(i) == ",":
                    i = skip_ws(i + 1)
                    continue
                if at(i) == close:
                    return i + 1
                return fail(f"unexpected character at offset {i}")
        m = TOKEN_RE.match(text[i : i + 4096])
        if not m:
            fail(f"unexpected character at offset {i}")
        return i + len(m.group(0))

    def split_trace():
        """Top-level members as dicts plus element texts of "states"."""
        i = skip_ws(0)
        if at(i) != "{":
            fail("trace is not a JSON object")
        i = skip_ws(i + 1)
        members = []
        if at(i) != "}":
            while True:
                if at(i) != '"':
                    fail("expected object key")
                key_end = scan_string(i)
                try:
                    key = json.loads(text[i:key_end])
                except ValueError:
                    fail("bad object key")
                v = skip_ws(key_end)
                if at(v) != ":":
                    fail('expected ":"')
                v = skip_ws(v + 1)
                v_end = scan_value(v, 1)
                members.append({"key": key, "start": i, "valueStart": v, "valueEnd": v_end})
                i = skip_ws(v_end)
                if at(i) == ",":
                    i = skip_ws(i + 1)
                    continue
                if at(i) == "}":
                    i += 1
                    break
                fail(f"unexpected character at offset {i}")
        else:
            i += 1
        if skip_ws(i) != n_text:
            fail("trailing data after the trace")
        seen = set()
        for m in members:
            if m["key"] in seen:
                fail(f'duplicate top-level key "{m["key"]}"')
            seen.add(m["key"])
        sm = next((m for m in members if m["key"] == "states"), None)
        if not sm or at(sm["valueStart"]) != "[":
            fail("Missing states")
        states = []
        j = skip_ws(sm["valueStart"] + 1)
        if at(j) != "]":
            while True:
                e = scan_value(j, 2)
                states.append(text[j:e])
                j = skip_ws(e)
                if at(j) == ",":
                    j = skip_ws(j + 1)
                    continue
                if at(j) == "]":
                    break
                fail(f"unexpected character at offset {j}")
        return members, states

    members, states = split_trace()
    if not states:
        raise ShrinkError("Missing states")
    os.makedirs(".raven", exist_ok=True)
    # relative like ".raven/shrink.XXXX": the runner echoes this path back in diagnostics
    tmpdir = os.path.relpath(tempfile.mkdtemp(prefix="shrink.", dir=".raven"))
    case_file = tmpdir + "/case.json"

    def prefix(n):
        parts = []
        for m in members:
            raw = text[m["valueStart"] : m["valueEnd"]]
            if m["key"] == "states":
                parts.append(f"{text[m['start'] : m['valueStart']]}[{','.join(states[:n])}]")
            elif m["key"] == "loop":
                # loop is the index of the state the lasso returns to: it needs loop < n.
                if not INT_RE.fullmatch(raw) or int(raw) < n:
                    parts.append(text[m["start"] : m["valueEnd"]])
            else:
                parts.append(text[m["start"] : m["valueEnd"]])
        return "{" + ",".join(parts) + "}\n"

    def dump(o):
        return json.dumps(o, ensure_ascii=False, separators=(",", ":"))

    def once(n):
        with open(case_file, "wb") as fh:
            fh.write(prefix(n).encode("utf-8"))
        result = subprocess.run([runner, case_file], capture_output=True, text=True, encoding="utf-8", errors="replace")
        if result.returncode == 0:
            return {"fails": False}
        m = next((ln for ln in result.stderr.split("\n") if ln.startswith(case_file + " step ")), None)
        if result.returncode != 1 or not m:
            status = result.returncode if result.returncode >= 0 else "null"
            raise ShrinkError(f"Runner crashed or failed without a step diagnostic (status {status}):\n{result.stderr}")
        d = DIAG_RE.match(m)
        if not d:
            raise ShrinkError(f"Unparseable step diagnostic: {m}")
        return {"fails": True, "step": int(d.group(1)), "action": d.group(2), "kind": d.group(3) or "LEGACY"}

    # Two probes per prefix; they must agree exactly.
    def probe(n):
        a = once(n)
        b = once(n)
        if a != b:
            raise ShrinkError(f"Nondeterministic failure at prefix {n}: {dump(a)} vs {dump(b)}")
        return a

    try:
        lo, hi = 1, len(states)
        whole = probe(hi)
        if not whole["fails"]:
            raise ShrinkError("Trace passes replay")
        if whole["kind"] in ("PARSE", "BAD_TRACE"):
            raise ShrinkError(
                f"Refusing to shrink: the trace is malformed (step {whole['step']} action {whole['action']} kind {whole['kind']}), not a step failure"
            )
        while lo < hi:
            mid = (lo + hi) // 2
            if probe(mid)["fails"]:
                hi = mid
            else:
                lo = mid + 1
        final = probe(hi)
        if not final["fails"] or final["step"] != hi - 1:
            raise ShrinkError(f"Minimal prefix of {hi} states does not fail at its last state ({dump(final)})")
        if final["kind"] != whole["kind"] or final["action"] != whole["action"]:
            raise ShrinkError(f"Minimal prefix fails differently from the input ({dump(final)} vs {dump(whole)})")
        with open(output, "xb") as fh:
            fh.write(prefix(hi).encode("utf-8"))
        print("First failing step", hi - 1)
        print(f"Failure: action {final['action']} kind {final['kind']}")
    finally:
        shutil.rmtree(tmpdir)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ShrinkError, OSError) as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(1)
