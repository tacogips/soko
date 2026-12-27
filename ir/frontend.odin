package ir

// Frontend: real Odin source -> typed, source-located IR.
//
// Parsing is done by Odin's own `core:odin/parser`; this file adds the name
// resolution and type checking of the supported fragment. Everything the
// fragment does not cover is rejected with a Diagnostic (code + file:line:col)
// rather than skipped. Expression and statement lowering is in lower.odin,
// structural rejections in checks.odin.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:slice"
import "core:strings"

Options :: struct {
    // Overflow mode of procedures without @(raven_checked) / @(raven_wrap).
    default_mode: Overflow_Mode,
    // .Core (default) is the stage 6-9 fragment; .Advanced adds arrays, slices,
    // annotated loops and `import "raven:spec"`.
    fragment:     Fragment,
}

Source_File :: struct {
    name: string,
    src:  string,
}

Entry_Kind :: enum u8 {
    Unknown, // `Name :: Ident`, alias or constant, decided on first use
    Struct,
    Enum,
    Alias,
    Const,
    Proc,
    Generic_Struct, // stage 12: `S :: struct($T: typeid, $N: u32) {...}`, only instantiated, never lowered itself
    Generic_Proc, // stage 12: a procedure with `$` parameters
}

Resolve_State :: enum u8 {
    Unresolved,
    Resolving,
    Done,
}

Entry :: struct {
    name:       string,
    kind:       Entry_Kind,
    vd:         ^ast.Value_Decl,
    state:      Resolve_State,
    failed:     bool,
    classifying: bool,
    type:       Type, // Alias target, Const type
    cvalue:     i128,
    proc_index: int,
    checked:    Maybe(bool), // proc attribute: true raven_checked, false raven_wrap
    // stage 12
    gparams:    []Gparam, // Generic_Struct / Generic_Proc: compile-time parameters in declaration order
    poly_names: []string, // Generic_Proc: every `$` name, in order of first appearance
    inst_count: int, // Generic_*: distinct instances created
    subst:      ^Subst, // instance entries: the substitution their signature and body are lowered under
    inst:       ^Inst, // instance entries
}

Fn :: struct {
    pi:         int,
    scopes:     [dynamic]map[string]int, // name -> local id, STATE_SLOT for the state parameter
    state_name: string,
    mode:       Overflow_Mode,
    tmp_count:  int,
    // enclosing breakable statements, innermost last: true for a loop, false for a switch
    breakables: [dynamic]bool,
    // stage 13: locals that stand for a pointer (a `^T` parameter or a scoped borrow `p := &place`): the local
    // holds the pointee; the pointer itself may only be dereferenced (`p^`, `p.f`, `p[i]`) or reborrowed
    ptrs:       map[int]bool,
}

STATE_SLOT :: -1

Ctx :: struct {
    m:         ^Module,
    entries:   [dynamic]^Entry,
    by_name:   map[string]^Entry,
    interned:  map[string]string,
    fn:        ^Fn,
    const_ctx: bool,
    advanced:  bool, // Options.fragment == .Advanced
    spec_name: string, // local name of `import "raven:spec"`, "" when not imported
    // stage 12 (monomorphization, see mono.odin)
    subst:       ^Subst, // active substitution while an instance is lowered
    cur_inst:    ^Inst, // instance being lowered (diagnostic notes, nesting depth)
    struct_chain: [dynamic]^Inst, // struct instances being lowered, innermost last
    insts:       map[string]^Inst, // by mangled name
    struct_insts: map[string]^Inst, // concrete struct name -> instance
    pending:     [dynamic]^Entry, // proc instances whose body is not lowered yet
    call_cache:  map[Call_Key]Call_Inst,
    suppressed:  int, // calls dropped after an error reported elsewhere (keeps E_MISSING_RETURN from piling on)
    refused:     Expr, // the Invalid expression handed out when an expression cannot be allocated
}

Parse_Sink :: struct {
    c: ^Ctx,
}

// ---------------------------------------------------------------- loading

load_source :: proc(name, src: string, opts := Options{}, backing := context.allocator) -> ^Module {
    files := []Source_File{{name, src}}
    return load_files(files, opts, backing)
}

// Load one .odin file or every non-test .odin file of a directory (one package).
load_path :: proc(path: string, opts := Options{}, backing := context.allocator) -> ^Module {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, backing, backing)
    defer mem.dynamic_arena_destroy(&arena)
    refused := false
    gate := Alloc_Gate{mem.dynamic_arena_allocator(&arena), &refused}
    tmp := gate_allocator(&gate)

    files: [dynamic]Source_File
    files.allocator = tmp
    io_error := ""
    // Every step stops at the first refusal: a shorter list of names or files is not a smaller package.
    if os.is_directory(path) {
        infos, err := os.read_all_directory_by_path(path, tmp)
        if err != nil {
            io_error = fmt.aprintf("cannot read directory %s", path, allocator = tmp)
        } else if !refused {
            names: [dynamic]string
            names.allocator = tmp
            for info in infos {
                if strings.has_suffix(info.name, ".odin") && !strings.has_suffix(info.name, "_test.odin") {
                    append(&names, info.name)
                    if refused {
                        break
                    }
                }
            }
            slice.sort(names[:])
            for n in names {
                if refused {
                    break
                }
                full, join_err := os.join_path([]string{path, n}, tmp)
                if join_err != nil || refused {
                    refused = true
                    break
                }
                data, rerr := os.read_entire_file_from_path(full, tmp)
                if rerr != nil {
                    io_error = fmt.aprintf("cannot read %s", full, allocator = tmp)
                    break
                }
                if refused {
                    break
                }
                append(&files, Source_File{n, string(data)})
            }
            if io_error == "" && !refused && len(files) == 0 {
                io_error = fmt.aprintf("no .odin files in %s", path, allocator = tmp)
            }
        }
    } else {
        data, err := os.read_entire_file_from_path(path, tmp)
        if err != nil {
            io_error = fmt.aprintf("cannot read %s", path, allocator = tmp)
        } else if !refused {
            _, base := os.split_path(path)
            append(&files, Source_File{base, string(data)})
        }
    }
    // Incomplete input is never parsed: an empty load gives the rejected module.
    incomplete := refused || io_error != ""
    m := load_files(nil if incomplete else files[:], opts, backing)
    if incomplete && m != &rejected_module {
        m.rejected = true
        m.refused ||= refused
    }
    if io_error != "" && m != &rejected_module {
        context.allocator = m.alloc
        record_diag(m, Diagnostic{.E_IO, Source_Span{file = strings.clone(path)}, strings.clone(io_error)})
    }
    return m
}

// The answer when not even a Module can be had: rejected, without diagnostics, and never written
// or freed.
@(private, rodata)
rejected_module := Module{rejected = true}

// The result is rejected, and still readable and destroyable, when an allocation is refused.
load_files :: proc(inputs: []Source_File, opts: Options, backing: mem.Allocator) -> ^Module {
    m, merr := new(Module, backing)
    if merr != nil {
        return &rejected_module
    }
    m.backing = backing
    m.default_mode = opts.default_mode
    m.fragment = opts.fragment
    mem.dynamic_arena_init(&m.arena, backing, backing)
    mem.dynamic_arena_init(&m.scratch, backing, backing)
    m.scratch_gate = {mem.dynamic_arena_allocator(&m.scratch), &m.refused}
    m.alloc = {module_alloc_proc, &m.arena}

    m.diags.allocator = m.alloc // not the syntax arena, which parse errors are reported from

    ast_arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&ast_arena, backing, backing)
    defer mem.dynamic_arena_destroy(&ast_arena)
    ast_gate := Alloc_Gate{mem.dynamic_arena_allocator(&ast_arena), &m.refused}
    ast_alloc := gate_allocator(&ast_gate)

    context.allocator = m.alloc
    // Temporaries of lowering and analysis live as long as the module, and refuse like it does.
    context.temp_allocator = gate_allocator(&m.scratch_gate)
    c, cerr := new(Ctx)
    if cerr != nil {
        m.rejected = true
        return m
    }
    c.m = m
    c.advanced = opts.fragment == .Advanced
    c.by_name = make(map[string]^Entry)
    c.interned = make(map[string]string)
    c.insts = make(map[string]^Inst)
    c.struct_insts = make(map[string]^Inst)
    c.call_cache = make(map[Call_Key]Call_Inst)

    parsed: [dynamic]^ast.File
    parse_errors := 0
    for in_file in inputs {
        sum: [sha2.DIGEST_SIZE_256]byte
        sctx: sha2.Context_256
        sha2.init_256(&sctx)
        sha2.update(&sctx, transmute([]byte)in_file.src)
        sha2.final(&sctx, sum[:])
        append(&m.files, File_Info{strings.clone(in_file.name), hex_string(sum[:])})
        if m.refused {
            break // a file may be missing: nothing that depends on the whole package may run
        }

        before := len(m.diags)
        if reason := build_selection_reason(in_file); reason != "" {
            diag(c, .E_UNSUPPORTED_SYNTAX,
                Source_Span{file = intern(c, in_file.name), start_line = 1, start_col = 1, end_line = 1, end_col = 1}, "%s", reason)
            parse_errors += 1
            continue
        }
        f := parse_one(c, in_file, ast_alloc)
        if len(m.diags) > before || f == nil {
            parse_errors += 1
        } else {
            append(&parsed, f)
        }
    }
    if parse_errors == 0 && !m.refused {
        lower_files(c, parsed[:])
    }
    finish_diags(m)
    if m.refused {
        m.rejected = true
    }
    return m
}

// Odin excludes files by `#+build` lines and by `_<os>` / `_<arch>` file name
// suffixes. The extractor does not evaluate build constraints, so it would load
// files the native package never compiles. Reject them instead.
BUILD_SUFFIXES :: []string{
    "windows", "darwin", "linux", "essence", "freebsd", "openbsd", "netbsd", "haiku", "wasi", "js", "orca",
    "freestanding", "amd64", "i386", "arm32", "arm64", "wasm32", "wasm64p32", "riscv64",
}

build_selection_reason :: proc(f: Source_File) -> string {
    stem := strings.trim_suffix(f.name, ".odin")
    if i := strings.last_index_byte(stem, '_'); i > 0 {
        suffix := stem[i + 1:]
        for s in BUILD_SUFFIXES {
            if s == suffix {
                return fmt.tprintf("file name suffix '_%s' is a build constraint, which the extractor does not evaluate", suffix)
            }
        }
        // `name_os_arch.odin`
        if j := strings.last_index_byte(stem[:i], '_'); j > 0 {
            for s in BUILD_SUFFIXES {
                if s == stem[j + 1:i] {
                    return fmt.tprintf("file name suffix '_%s' is a build constraint, which the extractor does not evaluate", stem[j + 1:i])
                }
            }
        }
    }
    // file-level directives are the `#+` lines before `package`
    rest := f.src
    for len(rest) > 0 {
        line: string
        if nl := strings.index_byte(rest, '\n'); nl >= 0 {
            line, rest = rest[:nl], rest[nl + 1:]
        } else {
            line, rest = rest, ""
        }
        t := strings.trim_space(line)
        if strings.has_prefix(t, "#+build") {
            return "a '#+build' constraint is not evaluated by the extractor"
        }
        if strings.has_prefix(t, "package") {
            break
        }
    }
    return ""
}

parse_one :: proc(c: ^Ctx, in_file: Source_File, ast_alloc: mem.Allocator) -> ^ast.File {
    sink := Parse_Sink{c}
    saved := context
    context.allocator = ast_alloc
    context.user_ptr = &sink

    pkg, pkg_err := new(ast.Package)
    if pkg_err != nil {
        context = saved
        c.m.rejected = true
        return nil
    }
    pkg.kind = .Normal
    pkg.fullpath = in_file.name
    f, file_err := new(ast.File)
    if file_err != nil {
        context = saved
        c.m.rejected = true
        return nil
    }
    f.pkg = pkg
    f.fullpath = in_file.name
    f.src = in_file.src
    p := parser.default_parser()
    p.err = parse_error_handler
    p.warn = parse_warning_handler
    ok := parser.parse_file(&p, f)
    context = saved
    if !ok || f.syntax_error_count > 0 || p.error_count > 0 {
        if len(c.m.diags) == 0 || !diag_in_file(c, in_file.name) {
            diag(c, .E_PARSE, Source_Span{file = intern(c, in_file.name), start_line = 1, start_col = 1, end_line = 1, end_col = 1}, "syntax error")
        }
        return nil
    }
    return f
}

diag_in_file :: proc(c: ^Ctx, name: string) -> bool {
    for d in c.m.diags {
        if d.span.file == name {
            return true
        }
    }
    return false
}

parse_error_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
    sink := cast(^Parse_Sink)context.user_ptr
    c := sink.c
    text := fmt.aprintf(msg, ..args, allocator = c.m.alloc)
    record_diag(c.m, Diagnostic{.E_PARSE, pos_span(c, pos), text})
}

parse_warning_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {}

pos_span :: proc(c: ^Ctx, p: tokenizer.Pos) -> Source_Span {
    return Source_Span{file = file_label(c, p.file), start_line = p.line, start_col = p.column, end_line = p.line, end_col = p.column}
}

file_label :: proc(c: ^Ctx, path: string) -> string {
    _, base := os.split_path(path)
    return intern(c, base)
}

node_span :: proc(c: ^Ctx, n: ^ast.Node) -> Source_Span {
    return Source_Span{
        file = file_label(c, n.pos.file),
        start_line = n.pos.line,
        start_col = n.pos.column,
        end_line = n.end.line,
        end_col = n.end.column,
    }
}

intern :: proc(c: ^Ctx, s: string) -> string {
    if v, ok := c.interned[s]; ok {
        return v
    }
    d := strings.clone(s, c.m.alloc)
    c.interned[d] = d
    return d
}

diag :: proc(c: ^Ctx, code: Diag_Code, span: Source_Span, format: string, args: ..any) {
    text := fmt.aprintf(format, ..args, allocator = c.m.alloc)
    if c.cur_inst != nil {
        text = fmt.aprintf("%s [in instantiation of '%s' at %s:%d:%d]", text, c.cur_inst.display, c.cur_inst.site.file,
            c.cur_inst.site.start_line, c.cur_inst.site.start_col, allocator = c.m.alloc)
    }
    record_diag(c.m, Diagnostic{code, span, text})
}

// The verdict does not depend on the diagnostic being stored: a list that cannot grow must not
// turn a rejected module into an accepted one.
record_diag :: proc(m: ^Module, d: Diagnostic) {
    m.rejected = true
    append(&m.diags, d)
}

diag_node :: proc(c: ^Ctx, code: Diag_Code, n: ^ast.Node, format: string, args: ..any) {
    diag(c, code, node_span(c, n), format, ..args)
}

finish_diags :: proc(m: ^Module) {
    slice.stable_sort_by(m.diags[:], proc(a, b: Diagnostic) -> bool {
        if a.span.file != b.span.file {
            return a.span.file < b.span.file
        }
        if a.span.start_line != b.span.start_line {
            return a.span.start_line < b.span.start_line
        }
        if a.span.start_col != b.span.start_col {
            return a.span.start_col < b.span.start_col
        }
        return a.code < b.code
    })
    // drop exact duplicates (same code and position)
    out := 0
    for i in 0 ..< len(m.diags) {
        d := m.diags[i]
        if out > 0 {
            prev := m.diags[out - 1]
            if prev.code == d.code && prev.span == d.span {
                continue
            }
        }
        m.diags[out] = d
        out += 1
    }
    resize(&m.diags, out)
}

// ---------------------------------------------------------------- drivers

lower_files :: proc(c: ^Ctx, files: []^ast.File) {
    m := c.m
    for f in files {
        if m.package_name == "" {
            m.package_name = intern(c, f.pkg_name)
        } else if m.package_name != f.pkg_name {
            diag(c, .E_PARSE, Source_Span{file = file_label(c, f.fullpath), start_line = 1, start_col = 1, end_line = 1, end_col = 1},
                "package '%s' differs from '%s'", f.pkg_name, m.package_name)
        }
    }
    for f in files {
        collect_decls(c, f)
    }
    // A lost declaration or name would change what the rest of the package means.
    if m.refused {
        return
    }
    if c.advanced {
        // Procedure and struct instances are appended while other bodies are being lowered; code holds pointers
        // into these arrays, so their storage must never move (instantiate_* fails closed at the capacity).
        if reserve(&c.m.procs, len(c.entries) + MAX_MONO_INSTANCES) != nil ||
           reserve(&c.m.structs, len(c.entries) + MAX_MONO_INSTANCES) != nil {
            c.m.rejected = true
            return // without the reserved storage the held pointers would move
        }
        validate_generics(c)
    }
    // types and constants first, in source order (dependencies resolve first)
    for e in c.entries {
        if e.kind != .Proc && !m.refused {
            resolve_entry(c, e)
        }
    }
    // procedure signatures, then bodies
    for e in c.entries {
        if e.kind == .Proc && !m.refused {
            resolve_signature(c, e)
        }
    }
    for e in c.entries {
        if e.kind == .Proc && !e.failed && !m.refused {
            lower_proc_body(c, e)
        }
    }
    // The analyses index what lowering built: after a refusal it may be incomplete.
    if m.refused {
        return
    }
    if c.advanced {
        drain_instances(c)
        if m.refused {
            return
        }
        check_uninstantiated(c)
        check_recursion_advanced(c)
        if module_ok(m) {
            classify_borrow_slices(c) // before the fixed point: `f(&xs[i])` writes through xs
            classify_slice_mutation(c)
            if m.refused {
                return // a write set is incomplete: no parameter mode and no borrow check may use it
            }
            finalize_param_modes(c)
            check_borrows(c)
        }
        if module_ok(m) {
            analyze_loops(c)
        }
    } else if module_ok(m) {
        check_recursion(c)
    }
    if module_ok(m) {
        for msg in validate_module(m) {
            diag(c, .E_INTERNAL, Source_Span{}, "%s", msg)
        }
    }
}

collect_decls :: proc(c: ^Ctx, f: ^ast.File) {
    for d in f.decls {
        #partial switch n in d.derived_stmt {
        case ^ast.Value_Decl:
            collect_value_decl(c, n)
        case ^ast.Import_Decl:
            collect_import(c, n)
        case ^ast.Foreign_Import_Decl:
            diag_node(c, .E_FOREIGN, n, "foreign imports are not part of the verified fragment")
        case ^ast.Foreign_Block_Decl:
            diag_node(c, .E_FOREIGN, n, "foreign blocks are not part of the verified fragment")
        case ^ast.When_Stmt:
            diag_node(c, .E_WHEN, n, "`when` is not supported")
        case ^ast.Package_Decl:
        // handled by the parser
        case:
            diag_node(c, .E_UNSUPPORTED_SYNTAX, d, "unsupported top-level statement")
        }
    }
}

// The only import of the advanced fragment is the zero-effect annotation
// package `import "raven:spec"` (no alias, no `using`, no attributes).
collect_import :: proc(c: ^Ctx, n: ^ast.Import_Decl) {
    path := strings.trim(n.relpath.text, "\"`")
    if !c.advanced || path != "raven:spec" {
        diag_node(c, .E_IMPORT, n, "imports are not part of the verified fragment (no IO, OS or FFI)%s",
            " (the advanced fragment allows only import \"raven:spec\")" if c.advanced else "")
        return
    }
    if n.name.text != "" || n.is_using || len(n.attributes) > 0 {
        diag_node(c, .E_IMPORT, n, "import \"raven:spec\" must be imported without an alias, `using` or attributes")
        return
    }
    if c.spec_name != "" {
        diag_node(c, .E_IMPORT, n, "\"raven:spec\" is imported twice")
        return
    }
    c.spec_name = "spec"
}

collect_value_decl :: proc(c: ^Ctx, vd: ^ast.Value_Decl) {
    if vd.is_mutable {
        diag_node(c, .E_GLOBAL_VAR, vd.names[0], "global variables are not allowed (state must be passed explicitly)")
        return
    }
    if vd.is_using {
        diag_node(c, .E_USING, vd, "`using` is not supported")
        return
    }
    if len(vd.names) != 1 || len(vd.values) != 1 {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, vd, "a declaration must bind exactly one name to one value")
        return
    }
    name_ident, is_ident := vd.names[0].derived_expr.(^ast.Ident)
    if !is_ident {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, vd.names[0], "unsupported declaration name")
        return
    }
    name := intern(c, name_ident.name)
    if is_reserved_name(name) {
        diag_node(c, .E_DUPLICATE_DECL, name_ident, "'%s' redeclares a universe name or compiler temporary; the verified fragment does not model shadowing it", name)
        return
    }
    entry, entry_err := new(Entry)
    if entry_err != nil {
        c.m.rejected = true
        return
    }
    entry.name = name
    entry.vd = vd
    entry.proc_index = -1

    value := ast.unparen_expr(vd.values[0])
    switch v in value.derived_expr {
    case ^ast.Proc_Lit:
        entry.kind = .Proc
        if c.advanced && proc_is_generic(v.type) {
            entry.kind = .Generic_Proc
        }
        check_attributes(c, vd, entry, true)
    case ^ast.Struct_Type:
        entry.kind = .Struct
        if c.advanced && v.poly_params != nil {
            entry.kind = .Generic_Struct
        }
        check_attributes(c, vd, entry, false)
    case ^ast.Call_Expr:
        // `Buf4 :: Bounded_Buf(u32, 4)` is a type alias when the callee is a parametric struct (decided on
        // first use, the generic may be declared later); otherwise a constant expression as before
        entry.kind = .Const
        if c.advanced {
            entry.kind = .Unknown
        }
        check_attributes(c, vd, entry, false)
    case ^ast.Enum_Type:
        entry.kind = .Enum
        check_attributes(c, vd, entry, false)
    case ^ast.Ident:
        entry.kind = .Unknown
        check_attributes(c, vd, entry, false)
    case ^ast.Union_Type:
        diag_node(c, .E_UNION, value, "unions are not supported")
        return
    case ^ast.Distinct_Type:
        diag_node(c, .E_UNSUPPORTED_TYPE, value, "`distinct` types are not supported")
        return
    case ^ast.Proc_Group:
        diag_node(c, .E_UNSUPPORTED_SYNTAX, value, "procedure groups are not supported")
        return
    case ^ast.Array_Type:
        if !c.advanced {
            diag_node(c, .E_UNSUPPORTED_TYPE, value, "this type declaration is not part of the verified fragment")
            return
        }
        entry.kind = .Alias // `Row :: [3]u8`
        check_attributes(c, vd, entry, false)
    case ^ast.Bit_Set_Type, ^ast.Bit_Field_Type, ^ast.Map_Type, ^ast.Dynamic_Array_Type, ^ast.Pointer_Type,
         ^ast.Multi_Pointer_Type, ^ast.Matrix_Type, ^ast.Proc_Type, ^ast.Typeid_Type, ^ast.Helper_Type, ^ast.Poly_Type,
         ^ast.Fixed_Capacity_Dynamic_Array_Type, ^ast.Relative_Type:
        diag_node(c, .E_UNSUPPORTED_TYPE, value, "this type declaration is not part of the verified fragment")
        return
    case ^ast.Bad_Expr, ^ast.Implicit, ^ast.Undef, ^ast.Basic_Lit, ^ast.Basic_Directive, ^ast.Ellipsis, ^ast.Comp_Lit,
         ^ast.Tag_Expr, ^ast.Unary_Expr, ^ast.Binary_Expr, ^ast.Paren_Expr, ^ast.Selector_Expr, ^ast.Implicit_Selector_Expr,
         ^ast.Selector_Call_Expr, ^ast.Index_Expr, ^ast.Deref_Expr, ^ast.Slice_Expr, ^ast.Matrix_Index_Expr,
         ^ast.Field_Value, ^ast.Ternary_If_Expr, ^ast.Ternary_When_Expr, ^ast.Or_Else_Expr, ^ast.Or_Return_Expr,
         ^ast.Or_Branch_Expr, ^ast.Type_Assertion, ^ast.Type_Cast, ^ast.Auto_Cast, ^ast.Asm_Template, ^ast.Asm_Register,
         ^ast.Asm_Label, ^ast.Asm_Memory_Operand, ^ast.Asm_Register_Group:
        entry.kind = .Const
        check_attributes(c, vd, entry, false)
    case:
        diag_node(c, .E_UNSUPPORTED_SYNTAX, value, "unsupported declaration")
        return
    }
    if prev, dup := c.by_name[name]; dup {
        _ = prev
        diag_node(c, .E_DUPLICATE_DECL, name_ident, "'%s' is already declared", name)
        return
    }
    c.by_name[name] = entry
    append(&c.entries, entry)
}

// Names the frontend resolves itself before (or without) consulting scopes.
// Odin lets a program redeclare them, but the IR would read the builtin, so a
// declaration with one of these names is rejected rather than modelled.
// `_ret` is the compiler temporary of `return update_call(...)`.
is_reserved_name :: proc(name: string) -> bool {
    if _, is_int := int_kind_from_name(name); is_int {
        return true
    }
    switch name {
    case "bool", "true", "false", "nil", "_ret", "_call", "_par":
        return true
    }
    return false
}

// Only @(private) is accepted everywhere; @(raven_checked) / @(raven_wrap) select
// the overflow mode of a procedure. Values (`raven_wrap = false`) and
// contradictory modes are rejected.
check_attributes :: proc(c: ^Ctx, vd: ^ast.Value_Decl, entry: ^Entry, is_proc: bool) {
    seen_checked, seen_wrap := false, false
    for attr in vd.attributes {
        for elem in attr.elems {
            name := ""
            has_value := false
            if id, ok := elem.derived_expr.(^ast.Ident); ok {
                name = id.name
            } else if fv, ok2 := elem.derived_expr.(^ast.Field_Value); ok2 {
                has_value = true
                if field_id, ok3 := fv.field.derived_expr.(^ast.Ident); ok3 {
                    name = field_id.name
                }
            }
            switch {
            case name == "private":
            case is_proc && (name == "raven_checked" || name == "raven_wrap") && has_value:
                diag_node(c, .E_ATTRIBUTE, elem, "attribute '%s' takes no value", name)
            case is_proc && name == "raven_checked":
                seen_checked = true
                entry.checked = true
                if seen_wrap {
                    diag_node(c, .E_ATTRIBUTE, elem, "raven_checked and raven_wrap contradict each other")
                }
            case is_proc && name == "raven_wrap":
                seen_wrap = true
                entry.checked = false
                if seen_checked {
                    diag_node(c, .E_ATTRIBUTE, elem, "raven_checked and raven_wrap contradict each other")
                }
            case:
                diag_node(c, .E_ATTRIBUTE, elem, "attribute '%s' is not supported here (allowed: private, raven_checked, raven_wrap on procedures)", name)
            }
        }
    }
}

// ---------------------------------------------------------------- types

Type_Ctx :: enum u8 {
    Field,
    Param,
    Result,
    Local,
    Decl, // explicit type of a local declaration
    Elem, // element of an array or slice
}

resolve_type :: proc(c: ^Ctx, e: ^ast.Expr, where_: Type_Ctx) -> (t: Type, ok: bool) {
    if c.m.refused {
        return {}, false
    }
    x := ast.unparen_expr(e)
    switch n in x.derived_expr {
    case ^ast.Ident:
        name := n.name
        if c.subst != nil {
            if item, found := subst_find(c.subst, name); found {
                if item.bound && item.arg.is_type {
                    return item.arg.type, true
                }
                diag_node(c, .E_TYPE_MISMATCH, x, "'%s' is not a type parameter", name)
                return {}, false
            }
        }
        if k, is_int := int_kind_from_name(name); is_int {
            return type_int(k), true
        }
        switch name {
        case "bool":
            return type_bool(), true
        case "int", "uint", "uintptr":
            diag_node(c, .E_PLATFORM_INT, x, "platform-dependent type '%s'; use a fixed-width type (i8..i64, u8..u64)", name)
            return {}, false
        case "f16", "f32", "f64", "f16le", "f16be", "f32le", "f32be", "f64le", "f64be":
            diag_node(c, .E_FLOAT, x, "floating point type '%s' is not supported", name)
            return {}, false
        case "string", "cstring":
            diag_node(c, .E_STRING, x, "type '%s' is not supported", name)
            return {}, false
        case "any":
            diag_node(c, .E_ANY, x, "`any` is not supported")
            return {}, false
        case "rawptr":
            diag_node(c, .E_RAW_POINTER, x, "raw pointers are not supported")
            return {}, false
        case "rune", "byte", "i128", "u128", "b8", "b16", "b32", "b64", "typeid", "complex32", "complex64", "complex128",
             "quaternion64", "quaternion128", "quaternion256":
            diag_node(c, .E_UNSUPPORTED_TYPE, x, "type '%s' is not supported", name)
            return {}, false
        }
        entry, found := c.by_name[intern(c, name)]
        if !found {
            diag_node(c, .E_UNKNOWN_TYPE, x, "unknown type '%s'", name)
            return {}, false
        }
        if entry.kind == .Unknown {
            classify_unknown(c, entry)
        }
        #partial switch entry.kind {
        case .Generic_Struct:
            entry.inst_count += 1
            diag_node(c, .E_GENERIC_SPEC, x, "parametric struct '%s' needs its arguments: write %s(...)", name, name)
            return {}, false
        case .Struct:
            if !resolve_entry(c, entry) {
                return {}, false
            }
            return Type{kind = .Struct, name = entry.name}, true
        case .Enum:
            if !resolve_entry(c, entry) {
                return {}, false
            }
            return Type{kind = .Enum, name = entry.name}, true
        case .Alias:
            if !resolve_entry(c, entry) {
                return {}, false
            }
            return entry.type, true
        }
        diag_node(c, .E_UNKNOWN_TYPE, x, "'%s' is not a type", name)
        return {}, false
    case ^ast.Pointer_Type:
        switch where_ {
        case .Field:  diag_node(c, .E_POINTER_FIELD, x, "pointer-typed struct fields are not supported")
        case .Result:
            if c.advanced {
                diag_node(c, .E_BORROW_ESCAPE, x, "a procedure must not return a pointer: a borrow cannot outlive the call")
            } else {
                diag_node(c, .E_STATE_ESCAPE, x, "a procedure must not return a pointer")
            }
        case .Param:  diag_node(c, .E_RAW_POINTER, x, "pointer parameters other than the leading ^State are not supported")
        case .Local, .Decl:  diag_node(c, .E_RAW_POINTER, x, "pointer-typed locals are not supported")
        case .Elem:   diag_node(c, .E_RAW_POINTER, x, "pointer-typed array elements are not supported")
        }
        return {}, false
    case ^ast.Multi_Pointer_Type:
        diag_node(c, .E_RAW_POINTER, x, "multi-pointers are not supported")
    case ^ast.Array_Type:
        if c.advanced {
            return resolve_array_type(c, n, x, where_)
        }
        if n.len == nil {
            diag_node(c, .E_SLICE, x, "slices are not supported")
        } else {
            diag_node(c, .E_ARRAY, x, "fixed arrays are not supported yet")
        }
    case ^ast.Dynamic_Array_Type, ^ast.Fixed_Capacity_Dynamic_Array_Type:
        diag_node(c, .E_DYN_ARRAY, x, "dynamic arrays are not supported")
    case ^ast.Map_Type:
        diag_node(c, .E_MAP, x, "maps are not supported")
    case ^ast.Union_Type:
        diag_node(c, .E_UNION, x, "unions are not supported")
    case ^ast.Poly_Type:
        if c.subst != nil {
            return resolve_poly_type(c, n, x)
        }
        diag_node(c, .E_POLYMORPHIC, x, "polymorphic types are not supported")
    case ^ast.Typeid_Type:
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "`typeid` values do not exist at run time; only `$T: typeid` compile-time parameters are supported")
    case ^ast.Call_Expr:
        if c.advanced {
            return resolve_generic_application(c, n, x)
        }
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "this is not a supported type")
    case ^ast.Proc_Type:
        diag_node(c, .E_PROC_VALUE, x, "procedure-typed values are not supported")
    case ^ast.Selector_Expr:
        diag_node(c, .E_UNKNOWN_TYPE, x, "package-qualified types are not supported")
    case ^ast.Struct_Type, ^ast.Enum_Type:
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "anonymous struct/enum types are not supported; declare a named type")
    case ^ast.Distinct_Type:
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "`distinct` types are not supported")
    case ^ast.Bad_Expr, ^ast.Implicit, ^ast.Undef, ^ast.Basic_Lit, ^ast.Basic_Directive, ^ast.Ellipsis, ^ast.Proc_Lit,
         ^ast.Comp_Lit, ^ast.Tag_Expr, ^ast.Unary_Expr, ^ast.Binary_Expr, ^ast.Paren_Expr, ^ast.Implicit_Selector_Expr,
         ^ast.Selector_Call_Expr, ^ast.Index_Expr, ^ast.Deref_Expr, ^ast.Slice_Expr, ^ast.Matrix_Index_Expr,
         ^ast.Field_Value, ^ast.Ternary_If_Expr, ^ast.Ternary_When_Expr, ^ast.Or_Else_Expr, ^ast.Or_Return_Expr,
         ^ast.Or_Branch_Expr, ^ast.Type_Assertion, ^ast.Type_Cast, ^ast.Auto_Cast, ^ast.Proc_Group,
         ^ast.Helper_Type, ^ast.Bit_Set_Type, ^ast.Relative_Type, ^ast.Matrix_Type, ^ast.Bit_Field_Type, ^ast.Asm_Template,
         ^ast.Asm_Register, ^ast.Asm_Label, ^ast.Asm_Memory_Operand, ^ast.Asm_Register_Group:
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "this is not a supported type")
    case:
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "this is not a supported type")
    }
    return {}, false
}

// `[N]T` (N a constant, 1..MAX_STATIC_ARRAY_LEN) and `[]T`.
resolve_array_type :: proc(c: ^Ctx, n: ^ast.Array_Type, x: ^ast.Expr, where_: Type_Ctx) -> (t: Type, ok: bool) {
    if n.tag != nil {
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "array type tags (#soa, #simd, ...) are not supported")
        return {}, false
    }
    if n.len == nil {
        switch where_ {
        case .Field, .Elem:
            diag_node(c, .E_SLICE_FIELD, x, "a slice is a borrowed view and cannot be a struct field or an array element")
            return {}, false
        case .Result:
            diag_node(c, .E_SLICE_ESCAPE, x, "a procedure must not return a slice (it would outlive its owner)")
            return {}, false
        case .Local:
            diag_node(c, .E_SLICE, x, "slice types are only allowed as parameter types")
            return {}, false
        case .Param, .Decl:
        }
        elem, eok := resolve_type(c, n.elem, .Elem)
        if !eok {
            return {}, false
        }
        return type_slice(elem, c.m.alloc)
    }
    if q, is_q := n.len.derived_expr.(^ast.Unary_Expr); is_q && q.op.kind == .Question {
        diag_node(c, .E_ARRAY_LEN, x, "inferred array lengths `[?]T` are not supported; write the length")
        return {}, false
    }
    // A local type inside a procedure body is lowered in the procedure's scope, so that a local variable used as the
    // length is reported as "not a constant" (E_NOT_CONST) rather than as an unknown name (as spec.bound does).
    le: ^Expr
    if (where_ == .Local || where_ == .Decl) && c.fn != nil {
        le = lower_expr(c, n.len, Type{})
    } else {
        le = lower_expr_const(c, n.len)
    }
    if is_invalid(le) {
        return {}, false
    }
    length, lok := const_int_value(c, le)
    if !lok {
        return {}, false
    }
    if length < 1 || length > MAX_STATIC_ARRAY_LEN {
        diag_node(c, .E_ARRAY_LEN, n.len, "array length %v is outside 1..%d", length, MAX_STATIC_ARRAY_LEN)
        return {}, false
    }
    elem, eok := resolve_type(c, n.elem, .Elem)
    if !eok {
        return {}, false
    }
    return type_array(elem, int(length), c.m.alloc)
}

classify_unknown :: proc(c: ^Ctx, e: ^Entry) {
    if e.kind != .Unknown {
        return
    }
    if e.classifying {
        e.kind = .Const // `A :: B`, `B :: A`: a cycle, reported when resolved
        return
    }
    e.classifying = true
    defer e.classifying = false
    if call, is_call := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Call_Expr); is_call {
        // only reachable in the advanced fragment: `A :: G(args)` is a type when G is a parametric struct
        e.kind = .Const
        if gid, gok := ast.unparen_expr(call.expr).derived_expr.(^ast.Ident); gok {
            if other, found := c.by_name[intern(c, gid.name)]; found && other.kind == .Generic_Struct {
                e.kind = .Alias
            }
        }
        return
    }
    id := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Ident)
    name := id.name
    is_type := false
    if _, ok := int_kind_from_name(name); ok {
        is_type = true
    } else if name == "bool" {
        is_type = true
    } else if other, found := c.by_name[intern(c, name)]; found {
        if other.kind == .Unknown {
            if other == e {
                e.kind = .Const // self reference; reported as a cycle when resolved
                return
            }
            classify_unknown(c, other)
        }
        is_type = other.kind == .Struct || other.kind == .Enum || other.kind == .Alias || other.kind == .Generic_Struct
    } else {
        // builtin type names we reject (int, f32, string, ...) are still aliases
        switch name {
        case "int", "uint", "uintptr", "f16", "f32", "f64", "string", "cstring", "any", "rawptr", "rune", "byte":
            is_type = true
        }
    }
    e.kind = is_type ? .Alias : .Const
}

resolve_entry :: proc(c: ^Ctx, e: ^Entry) -> bool {
    if c.m.refused {
        return false
    }
    if e.kind == .Unknown {
        classify_unknown(c, e)
    }
    if e.kind == .Generic_Struct || e.kind == .Generic_Proc {
        return !e.failed // never lowered itself, only instantiated
    }
    switch e.state {
    case .Done:
        return !e.failed
    case .Resolving:
        #partial switch e.kind {
        case .Struct:
            diag_node(c, .E_STRUCT_CYCLE, e.vd, "struct '%s' contains itself by value", e.name)
        case:
            diag_node(c, .E_CONST_CYCLE, e.vd, "'%s' depends on itself", e.name)
        }
        e.failed = true
        return false
    case .Unresolved:
    }
    e.state = .Resolving
    ok := false
    #partial switch e.kind {
    case .Struct: ok = lower_struct(c, e)
    case .Enum:   ok = lower_enum(c, e)
    case .Alias:  ok = lower_alias(c, e)
    case .Const:  ok = lower_const(c, e)
    case .Proc:   ok = true
    }
    e.state = .Done
    e.failed = !ok
    return ok
}

lower_alias :: proc(c: ^Ctx, e: ^Entry) -> bool {
    if e.vd.type != nil {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, e.vd, "type aliases cannot have a type annotation")
        return false
    }
    t, ok := resolve_type(c, e.vd.values[0], .Local)
    if !ok {
        return false
    }
    e.type = t
    return true
}

lower_struct :: proc(c: ^Ctx, e: ^Entry) -> bool {
    st := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Struct_Type)
    ok := true
    if st.poly_params != nil && c.subst == nil {
        diag_node(c, .E_POLYMORPHIC, st.poly_params, "polymorphic structs are not supported")
        ok = false
    }
    if st.is_raw_union {
        diag_node(c, .E_UNION, st, "raw unions are not supported")
        ok = false
    }
    if st.is_packed || st.is_no_copy || st.is_all_or_none || st.align != nil || st.min_field_align != nil ||
       st.max_field_align != nil || len(st.where_clauses) > 0 {
        diag_node(c, .E_UNSUPPORTED_TYPE, st, "struct layout directives and where clauses are not supported")
        ok = false
    }
    fields: [dynamic]Field_Decl
    if st.fields != nil {
        for f in st.fields.list {
            if .Using in f.flags {
                diag_node(c, .E_USING, f, "`using` fields are not supported")
                ok = false
                continue
            }
            if f.flags != {} || f.tag.text != "" || f.default_value != nil || f.type == nil {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, f, "unsupported struct field form")
                ok = false
                continue
            }
            ft, tok := resolve_type(c, f.type, .Field)
            if !tok {
                ok = false
            }
            for nm in f.names {
                id, is_id := nm.derived_expr.(^ast.Ident)
                if !is_id {
                    diag_node(c, .E_UNSUPPORTED_SYNTAX, nm, "unsupported field name")
                    ok = false
                    continue
                }
                fname := intern(c, id.name)
                dup := false
                for prev in fields {
                    if prev.name == fname {
                        dup = true
                    }
                }
                if dup {
                    diag_node(c, .E_DUPLICATE_DECL, nm, "duplicate field '%s'", fname)
                    ok = false
                    continue
                }
                append(&fields, Field_Decl{fname, ft, node_span(c, nm)})
            }
        }
    }
    if !ok {
        return false
    }
    // a refused field or declaration fails the entry: nothing may look it up
    if c.m.refused {
        return false
    }
    _, err := append(&c.m.structs, Struct_Decl{name = e.name, span = node_span(c, e.vd), fields = fields[:]})
    return err == nil
}

Member_Ref_Scan :: struct {
    visitor: ast.Visitor,
    names:   map[string]struct{},
    found:   string,
}

member_ref_visit :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
    if node == nil {
        return nil
    }
    s := cast(^Member_Ref_Scan)v
    if id, ok := node.derived.(^ast.Ident); ok {
        if id.name in s.names && s.found == "" {
            s.found = id.name
        }
    }
    return v
}

// Name of the first member of `et` (declared anywhere in it) that `e` mentions.
enum_member_ref :: proc(et: ^ast.Enum_Type, e: ^ast.Expr) -> string {
    s: Member_Ref_Scan
    s.names = make(map[string]struct{}, context.temp_allocator)
    for me in et.fields {
        n := me
        if fv, is_fv := me.derived_expr.(^ast.Field_Value); is_fv {
            n = fv.field
        }
        if id, is_id := n.derived_expr.(^ast.Ident); is_id {
            s.names[id.name] = {}
        }
    }
    s.visitor = ast.Visitor{visit = member_ref_visit}
    ast.walk(&s.visitor, e)
    return s.found
}

lower_enum :: proc(c: ^Ctx, e: ^Entry) -> bool {
    et := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Enum_Type)
    if et.is_using {
        diag_node(c, .E_USING, et, "`using` enums are not supported")
        return false
    }
    if et.base_type == nil {
        diag_node(c, .E_ENUM_BACKING, et, "enum '%s' needs an explicit fixed-width backing type, e.g. `enum u8`", e.name)
        return false
    }
    bt, bok := resolve_type(c, et.base_type, .Local)
    if !bok {
        return false
    }
    if bt.kind != .Int {
        diag_node(c, .E_ENUM_BACKING, et.base_type, "enum backing type must be a fixed-width integer")
        return false
    }
    ok := true
    members: [dynamic]Enum_Member
    next := i128(0)
    for me in et.fields {
        name_expr := me
        value_expr: ^ast.Expr
        if fv, is_fv := me.derived_expr.(^ast.Field_Value); is_fv {
            name_expr = fv.field
            value_expr = fv.value
        }
        id, is_id := name_expr.derived_expr.(^ast.Ident)
        if !is_id {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, me, "unsupported enum member")
            ok = false
            continue
        }
        if value_expr != nil {
            // Odin resolves a member name inside an enum initialiser to the
            // member, not to a package constant; the IR only knows the latter.
            if clash := enum_member_ref(et, value_expr); clash != "" {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, value_expr,
                    "enum initialiser refers to member '%s' of its own enum; use a literal value", clash)
                ok = false
                continue
            }
            ve := lower_expr_const(c, value_expr)
            v, vok := const_int_value(c, ve)
            if !vok {
                ok = false
                continue
            }
            next = v
        }
        if !in_range(bt.int_kind, next) {
            diag_node(c, .E_CONST_RANGE, me, "enum value %v does not fit %s", next, int_name(bt.int_kind))
            ok = false
            next += 1
            continue
        }
        mname := intern(c, id.name)
        dup := false
        for prev in members {
            if prev.name == mname {
                diag_node(c, .E_DUPLICATE_DECL, me, "duplicate enum member '%s'", mname)
                dup = true
            } else if prev.value == next {
                diag_node(c, .E_ENUM_DUPLICATE, me, "enum member '%s' repeats the value %v of '%s'", mname, next, prev.name)
                dup = true
            }
            if dup {
                break
            }
        }
        if dup {
            ok = false
        } else {
            append(&members, Enum_Member{mname, next, node_span(c, me)})
        }
        next += 1
    }
    if !ok {
        return false
    }
    if c.m.refused {
        return false
    }
    _, err := append(&c.m.enums, Enum_Decl{e.name, node_span(c, e.vd), bt.int_kind, members[:]})
    return err == nil
}

// `NAME :: expr` or `NAME : T : expr`
lower_const :: proc(c: ^Ctx, e: ^Entry) -> bool {
    saved_fn, saved_const := c.fn, c.const_ctx
    c.fn = nil
    c.const_ctx = true
    defer {
        c.fn = saved_fn
        c.const_ctx = saved_const
    }
    decl_type := Type{}
    if e.vd.type != nil {
        t, tok := resolve_type(c, e.vd.type, .Local)
        if !tok {
            return false
        }
        if t.kind == .Struct || t.kind == .Array || t.kind == .Slice {
            diag_node(c, .E_UNSUPPORTED_TYPE, e.vd.type, "struct and array constants are not supported")
            return false
        }
        decl_type = t
    }
    ex := lower_expr(c, e.vd.values[0], decl_type)
    if ex.type.kind == .Invalid {
        return false
    }
    if decl_type.kind != .Invalid {
        ex = coerce(c, ex, decl_type)
        if ex.type.kind == .Invalid {
            return false
        }
    }
    if ex.type.kind == .Struct || ex.type.kind == .Array || ex.type.kind == .Slice {
        diag_node(c, .E_UNSUPPORTED_TYPE, e.vd.values[0], "struct and array constants are not supported")
        return false
    }
    v, vok := const_int_value(c, ex)
    if !vok {
        return false
    }
    e.type = ex.type
    e.cvalue = v
    _, err := append(&c.m.consts, Const_Decl{e.name, node_span(c, e.vd), ex.type, v})
    return err == nil
}

// ---------------------------------------------------------------- procedures

resolve_signature :: proc(c: ^Ctx, e: ^Entry) {
    vd := e.vd
    pl := ast.unparen_expr(vd.values[0]).derived_expr.(^ast.Proc_Lit)
    pd := Proc_Decl{}
    pd.name = e.name
    pd.span = node_span(c, vd)
    pd.mode = c.m.default_mode
    if chk, has := e.checked.?; has {
        pd.mode = chk ? .Checked : .Wrap
    }
    ok := true

    if pl.body == nil {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, pl, "procedure without a body")
        ok = false
    }
    pt := pl.type
    if pt.generic && c.subst == nil {
        at: ^ast.Node = pt
        if pt.params != nil {
            outer: for f in pt.params.list {
                for nm in f.names {
                    if _, is_poly := nm.derived_expr.(^ast.Poly_Type); is_poly {
                        at = nm
                        break outer
                    }
                }
                if f.type != nil {
                    if _, is_poly := f.type.derived_expr.(^ast.Poly_Type); is_poly {
                        at = f.type
                        break outer
                    }
                }
            }
        }
        diag_node(c, .E_POLYMORPHIC, at, "polymorphic procedures are not supported")
        ok = false
    }
    if cc, has_cc := pt.calling_convention.(string); has_cc && cc != "contextless" {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, pt, "calling convention %s is not supported", cc)
        ok = false
    }
    if pl.tags != {} || pt.tags != {} || len(pl.where_clauses) > 0 || pt.diverging {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, pt, "procedure tags, where clauses and #no_return are not supported")
        ok = false
    }

    state_found := false
    if ok && pt.params != nil {
        for f in pt.params.list {
            if c.subst != nil && is_compile_time_param(f) {
                continue // `$T: typeid` / `$N: u32`: bound by the substitution, not a runtime parameter
            }
            flags := f.flags
            by_ptr := false
            if c.advanced && .By_Ptr in flags {
                by_ptr = true // a read-only parameter: the callee cannot observe a difference from a copy
                flags -= {.By_Ptr}
            }
            if flags != {} || f.default_value != nil || f.type == nil {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, f, "parameter qualifiers, defaults and inferred types are not supported")
                ok = false
                continue
            }
            _, is_ptr := f.type.derived_expr.(^ast.Pointer_Type)
            if by_ptr && is_ptr {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, f, "#by_ptr cannot qualify a pointer parameter")
                ok = false
                continue
            }
            for nm in f.names {
                id, is_id := nm.derived_expr.(^ast.Ident)
                if !is_id {
                    diag_node(c, .E_UNSUPPORTED_SYNTAX, nm, "unsupported parameter name")
                    ok = false
                    continue
                }
                pname := intern(c, id.name)
                if is_reserved_name(pname) {
                    diag_node(c, .E_DUPLICATE_DECL, nm, "'%s' redeclares a universe name or compiler temporary; the verified fragment does not model shadowing it", pname)
                    ok = false
                    continue
                }
                if is_ptr && c.advanced {
                    pointer := f.type.derived_expr.(^ast.Pointer_Type)
                    elem_t, eok := resolve_pointee(c, pointer.elem)
                    if !eok {
                        ok = false
                        continue
                    }
                    dup := false
                    for l in pd.locals {
                        if l.name == pname && pname != "_" {
                            dup = true
                        }
                    }
                    if dup || (state_found && pname == pd.state_name) {
                        diag_node(c, .E_DUPLICATE_DECL, nm, "duplicate parameter '%s'", pname)
                        ok = false
                        continue
                    }
                    if len(pd.locals) == 0 && !state_found && elem_t.kind == .Struct {
                        // the leading ^Struct is the mutable state (stage 6 semantics)
                        state_found = true
                        pd.kind = .State_Update
                        pd.state_type = elem_t.name
                        pd.state_name = pname
                        continue
                    }
                    // any other `^T`: an exclusive borrow; the local holds the pointee
                    ok &= add_param(c, &pd, pname, elem_t, .Mut_Ptr)
                    continue
                }
                if is_ptr {
                    pointer := f.type.derived_expr.(^ast.Pointer_Type)
                    if state_found {
                        diag_node(c, .E_MULTI_POINTER, nm, "only one pointer parameter (the mutable state) is allowed")
                        ok = false
                        continue
                    }
                    if len(pd.locals) > 0 {
                        diag_node(c, .E_STATE_PARAM_POSITION, nm, "the ^State parameter must be the first parameter")
                        ok = false
                        continue
                    }
                    elem_t, eok := resolve_type(c, pointer.elem, .Local)
                    if !eok {
                        ok = false
                        continue
                    }
                    if elem_t.kind != .Struct {
                        diag_node(c, .E_RAW_POINTER, f.type, "the pointer parameter must point to a struct")
                        ok = false
                        continue
                    }
                    state_found = true
                    pd.kind = .State_Update
                    pd.state_type = elem_t.name
                    pd.state_name = pname
                    continue
                }
                pt_, tok := resolve_type(c, f.type, .Param)
                if !tok {
                    ok = false
                    continue
                }
                dup := false
                for l in pd.locals {
                    if l.name == pname && pname != "_" {
                        dup = true
                    }
                }
                if dup || (state_found && pname == pd.state_name) {
                    diag_node(c, .E_DUPLICATE_DECL, nm, "duplicate parameter '%s'", pname)
                    ok = false
                    continue
                }
                ok &= add_param(c, &pd, pname, pt_, .Shared_Ptr if by_ptr else .Value)
            }
        }
    }
    pd.param_count = len(pd.locals)

    if ok && pt.results != nil {
        rl := pt.results.list
        if len(rl) != 1 || len(rl[0].names) != 0 {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, pt.results, "exactly one unnamed result is supported")
            ok = false
        } else {
            rt, rok := resolve_type(c, rl[0].type, .Result)
            if !rok {
                ok = false
            } else {
                pd.has_result = true
                pd.result = rt
            }
        }
    }

    pd.valid = ok
    e.failed = !ok
    e.proc_index = len(c.m.procs)
    if _, err := append(&c.m.procs, pd); err != nil {
        // no procedure to lower or call: fail the entry instead of naming a missing one
        c.m.rejected = true
        e.failed = true
        e.proc_index = -1
    }
}

// A parameter local and its mode are added together or not at all, so the two lists stay aligned.
add_param :: proc(c: ^Ctx, pd: ^Proc_Decl, name: string, type: Type, mode: Param_Mode) -> bool {
    if _, err := append(&pd.locals, Local{len(pd.locals), name, type, true, false}); err != nil {
        c.m.rejected = true
        return false
    }
    if _, err := append(&pd.param_modes, mode); err != nil {
        pop(&pd.locals)
        c.m.rejected = true
        return false
    }
    return true
}
