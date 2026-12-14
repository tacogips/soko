#!/usr/bin/env python3
"""Schema-driven Odin code generator for Quint models.

  codegen.py generate MANIFEST   write <prefix>_types.gen.odin and <prefix>_adapter.gen.odin
  codegen.py check    MANIFEST   fail if the checked-in files differ from fresh output

The schema comes from `quint typecheck --out`, i.e. Quint's own typechecked
IR, not from parsing .qnt text. Unsupported constructs fail closed.

Manifest (JSON, next to the generated files):
  spec      path to the .qnt file, relative to the repository root (cwd)
  package   Odin package name for the generated files
  prefix    file prefix, e.g. "kv_lease"
  module    Quint module name (optional when the spec has one module)
  action    {"var": "last"}            a sum-typed variable holds the action, or
            {"vars": ["op","amount"]}  flat variables form the action record
  int_types optional {"<Type.field | var>": "i32", ..., "default": "i64"}

Generated names (one model per Odin package): Expected, Action,
decode_expected, decode_action, plus one type and decoder per Quint type.
Decoders allocate slices from the allocator argument; pass an arena and
free it as a whole (nothing is freed individually).
"""

import hashlib
import json
import os
import re
import subprocess
import tempfile
import sys

KEYWORDS = set(
    """import foreign package typeid when where if else for switch in not_in do case break continue
fallthrough defer return proc struct union enum bit_set bit_field map dynamic auto_cast cast transmute distinct using
context or_else or_return or_break or_continue asm matrix nil true false""".split()
)
INT_TYPES = {"i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "int", "uint"}
IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
RESERVED_RE = re.compile(r"(Rec|Tuple)_[0-9]+")


def die(msg):
    print(f"codegen: {msg}", file=sys.stderr)
    sys.exit(1)


def jstr(v):
    """JSON.stringify for strings/numbers."""
    return json.dumps(v, ensure_ascii=False, separators=(",", ":"))


def locale_key(s):
    """Approximation of ICU root collation for [A-Za-z0-9_] names:
    '_' < digits < letters (case-insensitive); ties broken lowercase-first."""
    primary = []
    tertiary = []
    for ch in s:
        if ch == "_":
            primary.append((0, ch))
        elif ch.isdigit():
            primary.append((1, ch))
        elif ch.isalpha():
            primary.append((2, ch.lower()))
        else:
            primary.append((3, ch))
        tertiary.append(1 if ch.isupper() else 0)
    return (primary, tertiary)


def typecheck(spec):
    os.makedirs(".raven", exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="typecheck.", dir=".raven") as work:
        out = os.path.join(work, "result.json")
        try:
            r = subprocess.run(["quint", "typecheck", spec, "--out", out], capture_output=True, text=True)
            status = r.returncode
        except OSError:
            status = None
        if status != 0:
            die(f"quint typecheck {spec} failed (status {'null' if status is None else status}); run `quint typecheck {spec}` for details")
        with open(out, encoding="utf-8") as fh:
            ir = json.load(fh)
    if ir.get("errors"):
        die(f"typecheck errors in {spec}: {jstr(ir['errors'])}")
    return ir


def ident(name, where):
    if not isinstance(name, str) or not IDENT_RE.fullmatch(name):
        die(f'{where}: "{name}" is not a valid Odin identifier')
    if name in KEYWORDS:
        die(f'{where}: "{name}" is an Odin keyword; rename it in the Quint spec')
    return name


def generate(manifest_path):
    with open(manifest_path, "rb") as fh:
        manifest_bytes = fh.read()
    manifest = json.loads(manifest_bytes.decode("utf-8"))
    for k in ("spec", "package", "prefix"):
        if not isinstance(manifest, dict) or not manifest.get(k):
            die(f'manifest {manifest_path} lacks "{k}"')
    out_dir = os.path.dirname(manifest_path) or "."
    q_import = os.path.relpath("quint-odin", out_dir) or "."
    with open(manifest["spec"], "rb") as fh:
        spec_text = fh.read()
    fingerprint = hashlib.sha256(spec_text + b"\0" + manifest_bytes).hexdigest()
    ir = typecheck(manifest["spec"])

    mod = None
    if manifest.get("module"):
        mod = next((m for m in ir["modules"] if m.get("name") == manifest["module"]), None)
    elif len(ir["modules"]) == 1:
        mod = ir["modules"][0]
    if not mod:
        die(f"module not found or ambiguous in {manifest['spec']}")
    typedefs = {}
    variables = []
    for d in mod["declarations"]:
        if d.get("kind") == "typedef" and d.get("type"):
            typedefs[d["name"]] = d["type"]
        if d.get("kind") == "var":
            variables.append({"name": ident(d["name"], "variable"), "type": d.get("typeAnnotation")})
        # `import m as q from ...`: the types of m are visible as q::T (e.g. a model
        # whose transition system is extracted from Odin by raven-ir)
        if d.get("kind") == "import" and d.get("qualifiedName"):
            imported = next((m for m in ir["modules"] if m.get("name") == d.get("protoName")), None)
            if not imported:
                die(f"imported module {d.get('protoName')} is not part of the typechecked IR")
            for td in imported["declarations"]:
                if td.get("kind") == "typedef" and td.get("type"):
                    typedefs[f"{d['qualifiedName']}::{td['name']}"] = td["type"]
    if not variables:
        die(f"module {mod.get('name')} declares no variables")
    int_types = manifest.get("int_types") or {}
    default_int = int_types.get("default") or "i64"

    # ---- type registry -------------------------------------------------------
    decls = {}  # odin type name -> declaration text
    decoders = {}  # function name -> source
    memo = {}  # structural key -> {otype, dec}
    in_progress = set()
    used_int_paths = set()
    state = {"uses_entry": False, "counter": 0, "scope": ""}

    def decl_set(name, text):
        if name in decls:
            die(f'generated type name "{name}" is declared twice (name collision, e.g. a sum variant type vs a user type)')
        decls[name] = text

    def next_counter():
        n = state["counter"]
        state["counter"] += 1
        return n

    def int_type(path):
        used_int_paths.add(path)
        t = int_types.get(path) or default_int
        if t not in INT_TYPES:
            die(f"int_types[{path}] = {t} is not a supported Odin integer type")
        return t

    def prim(otype, fn, body):
        if fn not in decoders:
            decoders[fn] = f"{fn} :: proc(v: q.Value, a: mem.Allocator) -> ({otype}, q.Decode_Error) {{\n    {body}\n}}"
        return {"otype": otype, "dec": fn}

    def row_fields(t, path):
        fields = t.get("fields")
        if not fields or fields.get("kind") != "row":
            die(f"{path}: unexpected row shape")
        other = fields.get("other")
        if other and other.get("kind") != "empty":
            die(f"{path}: open (polymorphic) record rows are unsupported")
        return fields["fields"]

    def struct_decl(name, fields, path, tuple_like):
        infos = []
        for f in fields:
            fname = f"f{f['fieldName']}" if tuple_like else ident(f["fieldName"], f"{path}")
            infos.append({"fname": fname, "key": f["fieldName"], "info": info(f["fieldType"], f"{path}.{f['fieldName']}")})
        body = "\n".join(f"    {f['fname']}: {f['info']['otype']}," for f in infos)
        decl_set(name, f"{name} :: struct {{\n{body}\n}}")
        lines = []
        if tuple_like:
            lines.append(f"    t := q.expect_tuple(v, {len(infos)}) or_return")
        else:
            lines.append("    rec := q.expect_record(v) or_return")
            lines.append(f"    q.require_exact_fields(rec, {{{', '.join(jstr(f['key']) for f in infos)}}}) or_return")
        for i, f in enumerate(infos):
            src = f"t[{i}]" if tuple_like else f"q.field_value(rec, {jstr(f['key'])})"
            lines.append(
                f"    {{\n        x, e := {f['info']['dec']}({src}, a)\n"
                f"        if e != nil {{ return r, q.in_field(e, {jstr(f['key'])}) }}\n"
                f"        r.{f['fname']} = x\n    }}"
            )
        decoders[f"decode_{name}"] = (
            f"decode_{name} :: proc(v: q.Value, a: mem.Allocator) -> (r: {name}, err: q.Decode_Error) {{\n"
            + "\n".join(lines)
            + "\n    return\n}"
        )
        return {"otype": name, "dec": f"decode_{name}"}

    def key_of(t):
        k = t.get("kind")
        if k in ("int", "bool", "str"):
            return k
        if k == "const":
            return f"const:{t['name']}"
        if k in ("set", "list"):
            return f"{k}({key_of(t['elem'])})"
        if k == "fun":
            return f"fun({key_of(t['arg'])},{key_of(t['res'])})"
        if k == "tup":
            return f"tup({','.join(key_of(f['fieldType']) for f in row_fields(t, 'tuple'))})"
        if k == "rec":
            return f"rec({','.join(str(f['fieldName']) + ':' + key_of(f['fieldType']) for f in row_fields(t, 'record'))})"
        return f"?{k}"

    def info(t, path):
        kind = t.get("kind")
        if kind == "int":
            ot = int_type(path)
            return prim(ot, f"decode_{ot}", f"return q.expect_int(v, {ot})")
        if kind == "bool":
            return prim("bool", "decode_bool", "return q.expect_bool(v)")
        if kind == "str":
            return prim("string", "decode_string", "return q.expect_string(v)")
        if kind == "const":
            # inside a type imported as q::T, unqualified names mean q::<name>
            name = t["name"]
            scope = state["scope"]
            if "::" in name:
                full = name
            elif (scope + name) in typedefs:
                full = scope + name
            else:
                full = name
            d = typedefs.get(full)
            if not d:
                die(f"{path}: unknown type {name}")
            return named(full, d)
        if kind in ("set", "list"):
            key = f"{key_of(t)}@{path}"  # int widths may differ by path
            if key in memo:
                return memo[key]
            el = info(t["elem"], f"{path}[]")
            fn = f"decode_{kind}_{next_counter()}"
            res = {"otype": f"[]{el['otype']}", "dec": fn}
            memo[key] = res
            decoders[fn] = (
                f"{fn} :: proc(v: q.Value, a: mem.Allocator) -> (r: []{el['otype']}, err: q.Decode_Error) {{\n"
                f"    items := q.expect_{kind}(v) or_return\n"
                f"    out := q.alloc_slice({el['otype']}, len(items), a) or_return\n"
                f"    for item, i in items {{\n"
                f"        x, e := {el['dec']}(item, a)\n"
                f"        if e != nil {{ return nil, q.in_index(e, i) }}\n"
                f"        out[i] = x\n"
                f"    }}\n"
                f"    return out, nil\n"
                f"}}"
            )
            return res
        if kind == "fun":
            key = f"{key_of(t)}@{path}"
            if key in memo:
                return memo[key]
            k = info(t["arg"], f"{path}.key")
            val = info(t["res"], f"{path}.value")
            state["uses_entry"] = True
            entry = f"q.Entry({k['otype']}, {val['otype']})"
            fn = f"decode_map_{next_counter()}"
            res = {"otype": f"[]{entry}", "dec": fn}
            memo[key] = res
            decoders[fn] = (
                f"{fn} :: proc(v: q.Value, a: mem.Allocator) -> (r: []{entry}, err: q.Decode_Error) {{\n"
                f"    m := q.expect_map(v) or_return\n"
                f"    out := q.alloc_slice({entry}, len(m), a) or_return\n"
                f"    for entry, i in m {{\n"
                f"        key, ke := {k['dec']}(entry.key, a)\n"
                f'        if ke != nil {{ return nil, q.in_field(q.in_index(ke, i), "key") }}\n'
                f"        value, ve := {val['dec']}(entry.value, a)\n"
                f"        if ve != nil {{ return nil, q.in_index(ve, i) }}\n"
                f"        out[i] = {entry}{{key, value}}\n"
                f"    }}\n"
                f"    return out, nil\n"
                f"}}"
            )
            return res
        if kind == "tup":
            key = f"{key_of(t)}@{path}"
            if key in memo:
                return memo[key]
            res = struct_decl(f"Tuple_{next_counter()}", row_fields(t, path), path, True)
            memo[key] = res
            return res
        if kind == "rec":
            key = f"{key_of(t)}@{path}"
            if key in memo:
                return memo[key]
            res = struct_decl(f"Rec_{next_counter()}", row_fields(t, path), path, False)
            memo[key] = res
            return res
        if kind == "var":
            die(f"{path}: polymorphic type variable '{t.get('name')}' is unsupported")
        if kind == "oper":
            die(f"{path}: operator types cannot appear in state or actions")
        if kind == "sum":
            die(f"{path}: anonymous sum types are unsupported; declare a named type")
        die(f"{path}: unsupported Quint type kind '{kind}'")

    def named(full, d):
        nk = f"named:{full}"
        if nk in memo:
            return memo[nk]
        if full in in_progress:
            die(f"recursive type {full} is unsupported")
        in_progress.add(full)
        sep = full.rfind("::")
        name = full if sep < 0 else full[sep + 2 :]  # Odin type name
        saved_scope = state["scope"]
        state["scope"] = "" if sep < 0 else full[: sep + 2]
        ident(name, "type name")
        # Synthesized names (Rec_N, Tuple_N) and the generated Expected type must not
        # collide with user types.
        if name == "Action" and isinstance(action, dict) and "vars" in action:
            die('type name "Action" collides with the generated multi-variable Action record')
        if RESERVED_RE.fullmatch(name) or name == "Expected":
            die(
                f'type name "{name}" is reserved for generated types (collision with synthesized Rec_N/Tuple_N/Expected names); rename it in the Quint spec'
            )
        dk = d.get("kind")
        if dk == "rec":
            res = struct_decl(name, row_fields(d, name), name, False)
        elif dk == "tup":
            res = struct_decl(name, row_fields(d, name), name, True)
        elif dk == "sum":
            res = sum_decl(name, d)
        else:
            res = info(d, name)  # transparent alias
        state["scope"] = saved_scope
        in_progress.discard(full)
        memo[nk] = res
        return res

    def sum_decl(name, d):
        variants = row_fields(d, name)
        tags = [v["fieldName"] for v in variants]
        members = []
        cases = []
        for i, v in enumerate(variants):
            vname = f"{name}_{ident(v['fieldName'], name)}"
            members.append(vname)
            ft = v["fieldType"]
            fn_json = jstr(v["fieldName"])
            if ft.get("kind") == "tup" and len(row_fields(ft, vname)) == 0:
                decl_set(vname, f"{vname} :: struct {{}}")
                cases.append(
                    f"    case {i}:\n        if e := q.expect_unit(payload); e != nil {{ return nil, q.in_field(e, {fn_json}) }}\n        return {vname}{{}}, nil"
                )
            elif ft.get("kind") == "rec":
                r = struct_decl(vname, row_fields(ft, vname), vname, False)
                cases.append(
                    f"    case {i}:\n        x, e := {r['dec']}(payload, a)\n        if e != nil {{ return nil, q.in_field(e, {fn_json}) }}\n        return x, nil"
                )
            else:
                inner = info(ft, f"{vname}.value")
                decl_set(vname, f"{vname} :: struct {{\n    value: {inner['otype']},\n}}")
                cases.append(
                    f"    case {i}:\n        x, e := {inner['dec']}(payload, a)\n        if e != nil {{ return nil, q.in_field(e, {fn_json}) }}\n        return {vname}{{value = x}}, nil"
                )
        decl_set(name, f"{name} :: union {{\n" + "\n".join(f"    {m}," for m in members) + "\n}")
        decoders[f"decode_{name}"] = (
            f"decode_{name} :: proc(v: q.Value, a: mem.Allocator) -> ({name}, q.Decode_Error) {{\n"
            f"    idx, payload, err := q.decode_variant(v, {{{', '.join(jstr(t) for t in tags)}}})\n"
            f"    if err != nil {{ return nil, err }}\n"
            f"    switch idx {{\n"
            + "\n".join(cases)
            + '\n    }\n    return nil, q.Decode_Fault{.Type_Mismatch, "unreachable variant index", 0}\n}'
        )
        return {"otype": name, "dec": f"decode_{name}"}

    # ---- Action / Expected split ----------------------------------------------
    all_names = [v["name"] for v in variables]
    action = manifest.get("action")
    if isinstance(action, dict) and action.get("var"):
        v = next((x for x in variables if x["name"] == action["var"]), None)
        if not v:
            die(f"action var {action['var']} is not declared")
        action_vars = [v["name"]]
        r = info(v["type"], "Action")
        vt = v["type"]
        td = typedefs.get(vt["name"]) if vt.get("kind") == "const" else None
        if not (vt.get("kind") == "const" and td is not None and td.get("kind") == "sum"):
            die(f"action var {v['name']} must have a named sum type")
        action_decl = "" if r["otype"] == "Action" else f"Action :: {r['otype']}"
        action_decode = f"    return {r['dec']}(q.field_value(row, {jstr(v['name'])}), a)"
    elif isinstance(action, dict) and isinstance(action.get("vars"), list):
        action_vars = action["vars"]
        fields = []
        for n in action_vars:
            v = next((x for x in variables if x["name"] == n), None)
            if not v:
                die(f"action var {n} is not declared")
            fields.append({"name": n, "info": info(v["type"], f"Action.{n}")})
        action_decl = "Action :: struct {\n" + "\n".join(f"    {f['name']}: {f['info']['otype']}," for f in fields) + "\n}"
        action_decode = "\n".join(
            ["    r: Action"]
            + [
                f"    {{\n        x, e := {f['info']['dec']}(q.field_value(row, {jstr(f['name'])}), a)\n"
                f"        if e != nil {{ return r, q.in_field(e, {jstr(f['name'])}) }}\n"
                f"        r.{f['name']} = x\n    }}"
                for f in fields
            ]
            + ["    return r, nil"]
        )
    else:
        die('manifest "action" must be {"var": name} or {"vars": [names]}')

    expected_vars = [v for v in variables if v["name"] not in action_vars]
    if not expected_vars:
        die("no state variables remain after removing the action variables")
    exp_fields = [{"name": v["name"], "info": info(v["type"], f"Expected.{v['name']}")} for v in expected_vars]
    for k in int_types:
        if k != "default" and k not in used_int_paths:
            die(f'int_types key "{k}" matches no integer field or variable path (typo?)')
    expected_decl = "Expected :: struct {\n" + "\n".join(f"    {f['name']}: {f['info']['otype']}," for f in exp_fields) + "\n}"
    mod_suffix = f" (module {mod['name']})" if mod.get("name") else ""
    header = f"// Code generated by raven-quint codegen from {manifest['spec']}{mod_suffix}. DO NOT EDIT.\n// raven-codegen-fingerprint: {fingerprint}\n"

    sorted_decls = [decls[k] for k in sorted(decls, key=locale_key)]
    entry_import = f"import q {jstr(q_import)}\n\n" if state["uses_entry"] else ""
    types = f"{header}package {manifest['package']}\n\n{entry_import}" + "\n\n".join(x for x in [*sorted_decls, expected_decl, action_decl] if x) + "\n"

    sorted_decoders = [decoders[k] for k in sorted(decoders, key=locale_key)]
    names_json = ", ".join(jstr(n) for n in all_names)
    exp_body = "\n".join(
        f"    {{\n        x, e := {f['info']['dec']}(q.field_value(row, {jstr(f['name'])}), a)\n"
        f"        if e != nil {{ return r, q.in_field(e, {jstr(f['name'])}) }}\n"
        f"        r.{f['name']} = x\n    }}"
        for f in exp_fields
    )
    adapter = (
        f"{header}package {manifest['package']}\n\n"
        f"import \"core:mem\"\nimport q {jstr(q_import)}\n\n"
        "// Slices are allocated from `a`; use an arena and release it as a whole.\n"
        + "\n\n".join(sorted_decoders)
        + "\n\n"
        "decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {\n"
        f"    q.require_exact_fields(row, {{{names_json}}}) or_return\n"
        f"{exp_body}\n"
        "    return\n}\n\n"
        "decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {\n"
        f"    if e := q.require_exact_fields(row, {{{names_json}}}); e != nil {{ return {{}}, e }}\n"
        f"{action_decode}\n"
        "}\n"
    )
    return [
        (os.path.normpath(os.path.join(out_dir, f"{manifest['prefix']}_types.gen.odin")), types),
        (os.path.normpath(os.path.join(out_dir, f"{manifest['prefix']}_adapter.gen.odin")), adapter),
    ]


def main(argv):
    cmd = argv[0] if len(argv) > 0 else None
    manifest = argv[1] if len(argv) > 1 else None
    if cmd not in ("generate", "check") or not manifest:
        die("usage: codegen.py generate|check MANIFEST")
    if not os.path.exists(manifest):
        die(f"no such manifest: {manifest}")
    files = generate(os.path.relpath(manifest, ".") if os.path.abspath(manifest) == manifest else manifest)
    if cmd == "generate":
        for path, text in files:
            with open(path, "wb") as fh:
                fh.write(text.encode("utf-8"))
            print(f"wrote {path}")
    else:
        bad = 0
        for path, text in files:
            if not os.path.exists(path):
                print(f"codegen: missing {path}", file=sys.stderr)
                bad += 1
            else:
                with open(path, "rb") as fh:
                    cur = fh.read().decode("utf-8", errors="replace")
                if cur != text:
                    print(f"codegen: {path} is stale or edited; run raven-quint codegen {manifest}", file=sys.stderr)
                    bad += 1
        if bad:
            sys.exit(1)
        print(f"codegen: {len(files)} files up to date")


if __name__ == "__main__":
    main(sys.argv[1:])
