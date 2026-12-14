package main

// raven-ir command line:
//   raven-ir check [--checked] PATH...   typecheck and lower; print diagnostics as file:line:col
//   raven-ir dump [--checked] PATH       canonical JSON of the IR
//   raven-ir obligations [--checked] PATH   explicit overflow / partial-operation obligations
//   raven-ir extract-quint [--checked] [--module NAME] PATH [-o FILE]   executable Quint
//   raven-ir check-quint [--checked] [--module NAME] PATH FILE          FILE is a fresh extraction
//   raven-ir quint-vectors [--checked] [--module NAME] [--seed N] [--count N] PATH -o FILE
//                                         differential vectors: IR evaluator results as Quint tests
//   raven-ir extract-lean [--checked] [--module NAME] PATH [-o FILE]   standalone Lean 4 definitions
//   raven-ir check-lean [--checked] [--module NAME] PATH FILE          FILE is a fresh Lean extraction
//   raven-ir lean-vectors [--checked] [--module NAME] [--import MOD] [--seed N] [--count N] PATH -o FILE
//                                         differential vectors: IR evaluator results as Lean #guards
// PATH is one .odin file or a directory holding one package.

import ir ".."
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// --check-invariants: the Quint extraction (and its vectors) faults with Invariant_Violation on a false spec.invariant
check_invariants := false
// --quint-bound PROC=K (repeatable)
quint_bounds: [dynamic]ir.Quint_Bound
// --native PREFIX --native-import IMPORT (quint-vectors / lean-vectors, advanced modules): also write PREFIX.odin
// (a native driver calling the package's procedures with the same vectors) and PREFIX.expected (the evaluator's outcomes)
native_prefix := ""
native_import := ""

USAGE :: `raven-ir check [--checked] PATH...
raven-ir dump [--checked] PATH
raven-ir obligations [--checked] PATH
raven-ir extract-quint [--checked] [--module NAME] PATH [-o FILE]
raven-ir check-quint [--checked] [--module NAME] PATH FILE
raven-ir quint-vectors [--checked] [--module NAME] [--seed N] [--count N] PATH -o FILE
raven-ir extract-lean [--checked] [--module NAME] PATH [-o FILE]
raven-ir check-lean [--checked] [--module NAME] PATH FILE
raven-ir lean-vectors [--checked] [--module NAME] [--import MOD] [--seed N] [--count N] PATH -o FILE
raven-ir bounds [--checked] [--fragment=advanced] PATH   loops / recursive procedures without an explicit finite bound
  PATH is an .odin file or a directory with one package.
  --fragment=core|advanced  advanced adds arrays, slices, annotated loops, recursion, generics and borrows to the IR
                 (default core). Both backends translate all of it. Quint needs an explicit bound for loops and
                 recursion; Lean proves termination from the measures (no bound needed), and refuses with a
                 diagnostic what it does not translate (loops inside recursive procedures, calls inside spec expressions).
  --quint-bound PROC=K  Quint: bound the unbounded loops (and recursion) of PROC by K; it applies to the IR, so vectors agree
  --check-invariants  Quint / Lean: a false spec.invariant is a fault (Invariant_Violation); by default invariants are only documentation
  --native PREFIX --native-import PATH  emit PREFIX.odin and PREFIX.expected for advanced vectors
  --module   the Quint module / Lean namespace (default: package name / CamelCase package name)
  --import   Lean module that holds the extraction (default: proofs.extracted.<namespace>)
  --checked  make @(raven_checked) the default overflow mode (default is wrapping)
exit status: 0 success, 1 rejected source or stale/edited extraction, 2 usage`

main :: proc() {
    args := os.args[1:]
    if len(args) == 0 || args[0] == "help" || args[0] == "--help" {
        fmt.println(USAGE)
        os.exit(0 if len(args) > 0 else 2)
    }
    cmd := args[0]
    opts := ir.Options{}
    paths: [dynamic]string
    out_file := ""
    module_name := ""
    import_name := ""
    seed := u64(1)
    count := 24
    rest := args[1:]
    for i := 0; i < len(rest); i += 1 {
        a := rest[i]
        switch {
        case a == "--checked":
            opts.default_mode = .Checked
        case a == "--fragment=advanced":
            opts.fragment = .Advanced
        case a == "--fragment=core":
            opts.fragment = .Core
        case a == "--check-invariants":
            check_invariants = true
        case a == "--native" || a == "--native-import":
            if i + 1 >= len(rest) || rest[i+1] == "" || strings.has_prefix(rest[i+1], "-") {
                fmt.eprintfln("%s needs a value", a)
                os.exit(2)
            }
            i += 1
            if a == "--native" {
                native_prefix = rest[i]
            } else {
                native_import = rest[i]
            }
        case a == "--quint-bound":
            if i + 1 >= len(rest) {
                fmt.eprintfln("%s needs PROC=K", a)
                os.exit(2)
            }
            i += 1
            eq := strings.index_byte(rest[i], '=')
            lim, lim_ok := u64(0), false
            if eq > 0 {
                lim, lim_ok = strconv.parse_u64(rest[i][eq + 1:])
            }
            if !lim_ok || lim == 0 {
                fmt.eprintfln("--quint-bound needs PROC=K with K > 0, got %s", rest[i])
                os.exit(2)
            }
            append(&quint_bounds, ir.Quint_Bound{rest[i][:eq], lim})
        case a == "-o" || a == "--module" || a == "--import" || a == "--seed" || a == "--count":
            if i + 1 >= len(rest) || rest[i+1] == "" || strings.has_prefix(rest[i+1], "-") {
                fmt.eprintfln("%s needs a value", a)
                os.exit(2)
            }
            i += 1
            v := rest[i]
            switch a {
            case "-o":
                out_file = v
            case "--module":
                module_name = v
            case "--import":
                import_name = v
            case "--seed":
                n, ok := strconv.parse_u64(v)
                if !ok {
                    fmt.eprintfln("--seed needs an unsigned integer, got %s", v)
                    os.exit(2)
                }
                seed = n
            case "--count":
                n, ok := strconv.parse_int(v)
                if !ok || n < 1 || n > 100000 {
                    fmt.eprintfln("--count needs an integer in 1..100000, got %s", v)
                    os.exit(2)
                }
                count = n
            }
        case strings.has_prefix(a, "--"):
            fmt.eprintfln("unknown option %s", a)
            os.exit(2)
        case:
            append(&paths, a)
        }
    }
    if native_prefix != "" || native_import != "" {
        if (cmd != "quint-vectors" && cmd != "lean-vectors") || native_import == "" || native_prefix == "" {
            fmt.eprintln("--native PREFIX and --native-import PATH require a vector command and both options")
            os.exit(2)
        }
        for c in native_import {
            if !('A' <= c && c <= 'Z' || 'a' <= c && c <= 'z' || '0' <= c && c <= '9' || c == '_' || c == '-' || c == '/' || c == ':' || c == '.') {
                fmt.eprintln("invalid --native-import path")
                os.exit(2)
            }
        }
    }
    if len(paths) == 0 {
        fmt.eprintln(USAGE)
        os.exit(2)
    }
    switch cmd {
    case "check":
        status := 0
        for p in paths {
            if !check_one(p, opts) {
                status = 1
            }
        }
        os.exit(status)
    case "dump":
        if len(paths) != 1 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        m := load(paths[0], opts)
        if m == nil {
            os.exit(1)
        }
        os.write_string(os.stdout, ir.module_to_json(m))
    case "obligations":
        if len(paths) != 1 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        m := load(paths[0], opts)
        if m == nil {
            os.exit(1)
        }
        for ob in ir.collect_obligations(m) {
            fmt.printfln("%s: %v %s (%s)", ir.fmt_span(ob.span), ob.kind, ob.proc_name, ir.type_string(ob.type))
        }
    case "bounds":
        // Every dynamic loop and recursive procedure without an explicit finite bound.
        // A backend that cannot prove termination itself (Quint) must refuse these.
        if len(paths) != 1 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        m := load(paths[0], opts)
        if m == nil {
            os.exit(1)
        }
        gaps := ir.find_bound_gaps(m)
        for g in gaps {
            what := "loop" if g.is_loop else "recursive procedure"
            fmt.printfln("%s: unbounded %s in %s (needs spec.bound for a bounded backend)", ir.fmt_span(g.span), what, g.proc_name)
        }
        fmt.printfln("%d unbounded", len(gaps))
    case "extract-quint":
        if len(paths) != 1 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        text, ok := extract(paths[0], opts, module_name)
        if !ok {
            os.exit(1)
        }
        write_output(text, out_file)
    case "check-quint":
        if len(paths) != 2 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        fresh, ok := extract(paths[0], opts, module_name)
        if !ok {
            os.exit(1)
        }
        data, err := os.read_entire_file_from_path(paths[1], context.allocator)
        if err != nil {
            fmt.eprintfln("%s: cannot read the extraction", paths[1])
            os.exit(1)
        }
        // The `// source:` label is the path as typed, so another spelling of the same
        // path is not a change. It is outside the body hash, and the source content is
        // covered by the `source-file` sha256 lines, so the comparison ignores it.
        existing := with_source_label(string(data), fresh)
        switch ir.check_quint_text(existing, fresh) {
        case .Ok:
            fmt.printfln("ok %s is the extraction of %s", paths[1], paths[0])
        case .Malformed:
            fmt.eprintfln("%s: not a raven-ir Quint extraction (header missing)", paths[1])
            os.exit(1)
        case .Edited:
            fmt.eprintfln("%s: edited by hand (the body does not match its recorded hash); regenerate with raven-ir extract-quint", paths[1])
            os.exit(1)
        case .Stale:
            fmt.eprintfln("%s: stale; %s no longer produces this text (run raven-ir extract-quint)", paths[1], paths[0])
            have_lines := strings.split_lines(existing)
            want_lines := strings.split_lines(fresh)
            for i in 0 ..< min(len(have_lines), len(want_lines)) {
                if have_lines[i] != want_lines[i] {
                    fmt.eprintfln("  first difference at line %d:\n    file:  %s\n    fresh: %s", i + 1, have_lines[i], want_lines[i])
                    break
                }
            }
            os.exit(1)
        }
    case "quint-vectors":
        if len(paths) != 1 || out_file == "" {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        // vectors call the extraction, so a module the extractor refuses gets no vectors
        if _, extractable := extract(paths[0], opts, module_name); !extractable {
            os.exit(1)
        }
        m := load(paths[0], opts)
        if m == nil {
            os.exit(1)
        }
        if unknown, bounds_ok := ir.apply_quint_bounds(m, quint_bounds[:]); !bounds_ok {
            fmt.eprintfln("--quint-bound: '%s' is not a procedure of %s", unknown, paths[0])
            os.exit(2)
        }
        native := native_begin(m)
        text, ok := ir.quint_vectors(m, module_name if module_name != "" else m.package_name, seed, count, check_invariants = check_invariants, vec_native = native)
        if ok {
            native_end(native)
        }
        if !ok {
            fmt.eprintln("cannot generate vectors for this module")
            os.exit(1)
        }
        write_output(text, out_file)
    case "extract-lean":
        if len(paths) != 1 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        text, ok := extract_lean_text(paths[0], opts, module_name)
        if !ok {
            os.exit(1)
        }
        write_output(text, out_file)
    case "check-lean":
        if len(paths) != 2 {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        fresh, ok := extract_lean_text(paths[0], opts, module_name)
        if !ok {
            os.exit(1)
        }
        data, err := os.read_entire_file_from_path(paths[1], context.allocator)
        if err != nil {
            fmt.eprintfln("%s: cannot read the extraction", paths[1])
            os.exit(1)
        }
        // same as check-quint: the `-- source:` label is the path as typed and is outside the body hash
        existing := with_source_label(string(data), fresh, "--")
        switch ir.check_lean_text(existing, fresh) {
        case .Ok:
            fmt.printfln("ok %s is the Lean extraction of %s", paths[1], paths[0])
        case .Malformed:
            fmt.eprintfln("%s: not a raven-ir Lean extraction (header missing)", paths[1])
            os.exit(1)
        case .Edited:
            fmt.eprintfln("%s: edited by hand (the body does not match its recorded hash); regenerate with raven-ir extract-lean", paths[1])
            os.exit(1)
        case .Stale:
            fmt.eprintfln("%s: stale; %s no longer produces this text (run raven-ir extract-lean)", paths[1], paths[0])
            have_lines := strings.split_lines(existing)
            want_lines := strings.split_lines(fresh)
            for i in 0 ..< min(len(have_lines), len(want_lines)) {
                if have_lines[i] != want_lines[i] {
                    fmt.eprintfln("  first difference at line %d:\n    file:  %s\n    fresh: %s", i + 1, have_lines[i], want_lines[i])
                    break
                }
            }
            os.exit(1)
        }
    case "lean-vectors":
        if len(paths) != 1 || out_file == "" {
            fmt.eprintln(USAGE)
            os.exit(2)
        }
        // vectors call the extraction, so a module the extractor refuses gets no vectors
        if _, extractable := extract_lean_text(paths[0], opts, module_name); !extractable {
            os.exit(1)
        }
        m := load(paths[0], opts)
        if m == nil {
            os.exit(1)
        }
        namespace := module_name if module_name != "" else ir.lean_module_name(m.package_name)
        native := native_begin(m)
        text, ok := ir.lean_vectors(m, namespace, import_name if import_name != "" else fmt.aprintf("proofs.extracted.%s", namespace), seed, count, check_invariants = check_invariants, vec_native = native)
        if ok {
            native_end(native)
        }
        if !ok {
            fmt.eprintln("cannot generate Lean vectors for this module")
            os.exit(1)
        }
        write_output(text, out_file)
    case:
        fmt.eprintln(USAGE)
        os.exit(2)
    }
}

// Extraction of PATH as Lean text; diagnostics go to stderr.
extract_lean_text :: proc(path: string, opts: ir.Options, module_name: string) -> (string, bool) {
    m := load(path, opts)
    if m == nil {
        return "", false
    }
    text, diags, ok := ir.extract_lean(m, ir.Lean_Options{module_name = module_name, source_label = normalize_label(path), check_invariants = check_invariants})
    if !ok {
        for d in diags {
            shown := d
            if shown.span.file != "" {
                shown.span.file = fmt.tprintf("%s/%s", normalize_label(path), d.span.file) if os.is_directory(path) else path
            }
            fmt.eprintln(ir.format_diagnostic(shown))
        }
        fmt.eprintfln("%s: cannot extract Lean (%d error(s))", path, len(diags))
        return "", false
    }
    for d in diags { // warnings of a successful extraction
        shown := d
        if shown.span.file != "" {
            shown.span.file = fmt.tprintf("%s/%s", normalize_label(path), d.span.file) if os.is_directory(path) else path
        }
        fmt.eprintln(ir.format_diagnostic(shown))
    }
    return text, true
}

// `existing` with its `<comment> source:` header line replaced by the one of `fresh`.
with_source_label :: proc(existing, fresh: string, comment := "//") -> string {
    key := strings.concatenate({comment, " source: "}, context.temp_allocator)
    line_of :: proc(text, key, comment: string) -> (start, end: int, ok: bool) {
        pos := 0
        for pos < len(text) && strings.has_prefix(text[pos:], comment) {
            nl := strings.index_byte(text[pos:], '\n')
            if nl < 0 {
                return 0, 0, false
            }
            if strings.has_prefix(text[pos:], key) {
                return pos, pos + nl, true
            }
            pos += nl + 1
        }
        return 0, 0, false
    }
    es, ee, eok := line_of(existing, key, comment)
    fs, fe, fok := line_of(fresh, key, comment)
    if !eok || !fok {
        return existing
    }
    return strings.concatenate({existing[:es], fresh[fs:fe], existing[ee:]})
}

normalize_label :: proc(path: string) -> string {
    p := strings.trim_right(path, "/")
    for strings.has_prefix(p, "./") {
        p = p[2:]
    }
    return p
}

// Extraction of PATH as Quint text; diagnostics go to stderr.
extract :: proc(path: string, opts: ir.Options, module_name: string) -> (string, bool) {
    m := load(path, opts)
    if m == nil {
        return "", false
    }
    if unknown, bounds_ok := ir.apply_quint_bounds(m, quint_bounds[:]); !bounds_ok {
        fmt.eprintfln("--quint-bound: '%s' is not a procedure of %s", unknown, path)
        os.exit(2)
    }
    text, diags, ok := ir.extract_quint(m, ir.Quint_Options{module_name = module_name, source_label = normalize_label(path), check_invariants = check_invariants, cli_bounds = quint_bounds[:]})
    if !ok {
        for d in diags {
            shown := d
            if shown.span.file != "" {
                shown.span.file = fmt.tprintf("%s/%s", normalize_label(path), d.span.file) if os.is_directory(path) else path
            }
            fmt.eprintln(ir.format_diagnostic(shown))
        }
        fmt.eprintfln("%s: cannot extract Quint (%d error(s))", path, len(diags))
        return "", false
    }
    return text, true
}

write_output :: proc(text, out_file: string) {
    if out_file == "" {
        os.write_string(os.stdout, text)
        return
    }
    if err := os.write_entire_file(out_file, transmute([]byte)text); err != nil {
        fmt.eprintfln("cannot write %s", out_file)
        os.exit(1)
    }
}

// Load PATH; on rejection print every diagnostic and return nil.
load :: proc(path: string, opts: ir.Options) -> ^ir.Module {
    m := ir.load_path(path, opts)
    if !ir.module_ok(m) {
        is_dir := os.is_directory(path)
        for d in m.diags {
            shown := d
            if d.span.file != "" {
                shown.span.file = path if !is_dir else fmt.tprintf("%s/%s", strings.trim_right(path, "/"), d.span.file)
            } else {
                shown.span.file = path
            }
            fmt.eprintln(ir.format_diagnostic(shown))
        }
        fmt.eprintfln("%s: rejected with %d error(s)", path, len(m.diags))
        ir.destroy_module(m)
        return nil
    }
    return m
}

check_one :: proc(path: string, opts: ir.Options) -> bool {
    m := load(path, opts)
    if m == nil {
        return false
    }
    obligations := ir.collect_obligations(m)
    fmt.printfln("ok %s: package %s, %d enums, %d structs, %d consts, %d procs, %d obligations",
        path, m.package_name, len(m.enums), len(m.structs), len(m.consts), len(m.procs), len(obligations))
    ir.destroy_module(m)
    return true
}

// Keep driver generation local to this vector request.
native_begin :: proc(m: ^ir.Module) -> ^ir.Vec_Native {
    if native_prefix == "" {
        return nil
    }
    if !ir.module_is_advanced(m) {
        fmt.eprintln("--native requires a module using advanced constructs")
        os.exit(2)
    }
    return ir.vec_native_make(native_import)
}

native_end :: proc(native: ^ir.Vec_Native) {
    if native == nil {
        return
    }
    if native.k == 0 {
        fmt.eprintln("no native vectors were generated")
        os.exit(1)
    }
    driver, expected := ir.vec_native_texts(native)
    if err := os.write_entire_file(fmt.tprintf("%s.odin", native_prefix), driver); err != nil {
        fmt.eprintfln("%s.odin: cannot write", native_prefix)
        os.exit(1)
    }
    if err := os.write_entire_file(fmt.tprintf("%s.expected", native_prefix), expected); err != nil {
        fmt.eprintfln("%s.expected: cannot write", native_prefix)
        os.exit(1)
    }
}
