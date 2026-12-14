package main

// raven-lean: prove, audit, bindings, build, run, olean.

import "core:fmt"
import "core:os"
import "core:strings"

LEAN_USAGE :: `raven-lean prove [file]            compile with warnings as errors, then audit axioms
raven-lean audit [file]            axiom audit only
raven-lean bindings [file]         regenerate the checked-in Odin bindings
raven-lean build [file] [package]  check bindings, build the Lean library and the Odin package
raven-lean run [file] [package]    build, then run the Odin binary
raven-lean olean file              compile file (and the local modules it imports) to $RAVEN_LEAN_OLEAN
prove and audit first build every local module the file imports (import proofs.extracted.X ->
proofs/extracted/X.lean), audit its definitions (no sorry, no axiom, no code-replacing attribute) and
put the .olean files on LEAN_PATH, so a proof file can import an extraction from raven-ir.
Environment (defaults keep the starter layout):
  RAVEN_LEAN_SRC       root that local imports are resolved in (.)
  RAVEN_LEAN_OLEAN     where local .olean files go           (.raven/olean)
  RAVEN_LEAN_BINDINGS  checked-in bindings file          (lean-odin/lean.odin)
  RAVEN_LEAN_PACKAGE   Odin package name of the bindings (lean_odin)
  RAVEN_LEAN_LIB       library name: lib<name>.dylib|so  (raven)
  RAVEN_LEAN_OUT       build directory                   (.raven)
  RAVEN_LEAN_BIN       Odin output binary                ($RAVEN_LEAN_OUT/app)`

AUDIT :: "lean-odin/audit_axioms.py"

env_or :: proc(key, def: string) -> string {
	v := os.get_env_alloc(key, context.allocator)
	return v if v != "" else def
}

Lean_Ctx :: struct {
	src_root:  string,
	olean_dir: string, // absolute
	built:     map[string]bool,
}

// Puts the Lean toolchain installed by mise first on PATH (skipped when mise is not
// available or RAVEN_TOOL_LEAN names the compiler explicitly).
use_mise_lean :: proc() {
	if os.get_env_alloc("RAVEN_TOOL_LEAN", context.allocator) != "" {
		return
	}
	if _, found := find_tool("mise"); !found {
		return
	}
	out, code := run_capture({"mise", "where", "github:leanprover/lean4"})
	dir := strings.trim_space(out)
	if code != 0 || dir == "" {
		return
	}
	path := os.get_env_alloc("PATH", context.allocator)
	new_path := fmt.aprintf("%s/bin%c%s", dir, PATH_SEP, path) if path != "" else fmt.aprintf("%s/bin", dir)
	os.set_env("PATH", new_path)
}

is_blank :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\v' || c == '\f' || c == '\r'
}

// Drops leading blanks, then the word `word` when it is followed by a blank.
skip_word :: proc(s, word: string) -> (rest: string, found: bool) {
	n := 0
	for n < len(s) && is_blank(s[n]) {
		n += 1
	}
	t := s[n:]
	if strings.has_prefix(t, word) && len(t) > len(word) && is_blank(t[len(word)]) {
		return t[len(word):], true
	}
	return t, false
}

// Only the explicit olean command publishes artifacts. Each compilation uses
// its own search directory so unrecognised imports cannot resolve to previously
// generated local modules, and another verifier cannot remove our dependencies.
publish_oleans :: proc(root, scratch: string) -> int {
	files := make([dynamic]string)
	if !walk_files(scratch, ".olean", &files) || len(files) == 0 {
		return fail(EXIT_FAILURE, "no Lean modules produced in %s", scratch)
	}
	for rel in files {
		dst := join_path(root, rel)
		if !mkdir_p(dirname(dst)) {
			return fail(EXIT_FAILURE, "cannot create %s", dirname(dst))
		}
		if err := os.rename(join_path(scratch, rel), dst); err != nil {
			return fail(EXIT_FAILURE, "cannot publish %s: %v", dst, err)
		}
	}
	return 0
}

// The module named by an `import a.b.C` line. Lean accepts leading blanks and the modifiers
// `public`, `meta` before `import` and `all` after it; a line this does not recognise is not
// skipped silently, the local search path starts empty.
parse_import :: proc(line: string) -> (module: string, ok: bool) {
	rest := line
	for modifier in ([]string{"public", "meta"}) {
		rest, _ = skip_word(rest, modifier)
	}
	n := 0
	for n < len(rest) && is_blank(rest[n]) {
		n += 1
	}
	rest = rest[n:]
	if !strings.has_prefix(rest, "import") {
		return
	}
	rest = rest[len("import"):]
	n = 0
	for n < len(rest) && is_blank(rest[n]) {
		n += 1
	}
	if n == 0 {
		return
	}
	rest = rest[n:]
	rest, _ = skip_word(rest, "all")
	n = 0
	for n < len(rest) && is_blank(rest[n]) {
		n += 1
	}
	rest = rest[n:]
	m := 0
	for m < len(rest) {
		c := rest[m]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.' {
			m += 1
		} else {
			break
		}
	}
	if m == 0 {
		return
	}
	return rest[:m], true
}

// Every `import a.b.C` of `file` whose a/b/C.lean exists under src_root is a local module.
lean_build_imports :: proc(ctx: ^Lean_Ctx, file: string) -> int {
	text, ok := read_text(file)
	if !ok {
		return 0
	}
	for line in strings.split_lines(text) {
		module, is_import := parse_import(line)
		if !is_import {
			continue
		}
		slashed, _ := strings.replace_all(module, ".", "/")
		rel := strings.concatenate({slashed, ".lean"})
		if !os.is_file(join_path(ctx.src_root, rel)) {
			continue
		}
		if code := lean_build_module(ctx, rel); code != 0 {
			return code
		}
	}
	return 0
}

// Compiles one local module (path relative to src_root) to the olean directory, local
// imports first, and audits its definitions.
lean_build_module :: proc(ctx: ^Lean_Ctx, rel: string) -> int {
	if rel in ctx.built {
		return 0
	}
	ctx.built[rel] = true
	source := join_path(ctx.src_root, rel)
	if code := lean_build_imports(ctx, source); code != 0 {
		return code
	}
	stem := strings.trim_suffix(rel, ".lean")
	olean := join_path(ctx.olean_dir, strings.concatenate({stem, ".olean"}))
	if !mkdir_p(dirname(olean)) {
		return fail(EXIT_FAILURE, "cannot create %s", dirname(olean))
	}
	code := run({"lean", "-DwarningAsError=true", fmt.aprintf("--root=%s", ctx.src_root), "-o", olean, source})
	if code != 0 {
		return code
	}
	return run({"python", AUDIT, "defs", source})
}

// `^[A-Za-z][A-Za-z0-9_/]*$`, no "//" and no trailing "/".
valid_module_path :: proc(module: string) -> bool {
	m := strings.trim_prefix(module, ".raven/")
	if len(m) == 0 || !((m[0] >= 'A' && m[0] <= 'Z') || (m[0] >= 'a' && m[0] <= 'z')) {
		return false
	}
	for c in transmute([]byte)m {
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '/'
		if !ok {
			return false
		}
	}
	return !strings.contains(module, "//") && !strings.has_suffix(module, "/")
}

cmd_lean :: proc(args: []string) -> int {
	command := args[0] if len(args) > 0 else "help"
	rest := args[1:] if len(args) > 0 else args
	switch command {
	case "prove", "audit", "build", "run", "bindings", "olean":
	case "", "help", "--help":
		fmt.println(LEAN_USAGE)
		return 0
	case:
		fmt.eprintln(LEAN_USAGE)
		return EXIT_USAGE
	}
	use_mise_lean()

	file := rest[0] if len(rest) > 0 && rest[0] != "" else "proofs/Verified.lean"
	if !os.is_file(file) {
		fmt.eprintfln("No such Lean file: %s", file)
		return EXIT_USAGE
	}

	// Lean resolves symlinks before checking that the source lies under --root.
	default_root := "."
	if command == "olean" && strings.has_prefix(strings.trim_prefix(file, "./"), ".raven/") {
		default_root = ".raven"
		file = strings.trim_prefix(file, "./")
	}
	ctx := Lean_Ctx {
		src_root  = env_or("RAVEN_LEAN_SRC", default_root),
		olean_dir = absolute(env_or("RAVEN_LEAN_OLEAN", ".raven/olean")),
	}
	output := ctx.olean_dir
	private_modules := command == "prove" || command == "audit" || command == "olean"
	if private_modules {
		if !mkdir_p(output) {
			return fail(EXIT_FAILURE, "cannot create %s", output)
		}
		scratch, err := os.make_directory_temp(output, "verify.", context.allocator)
		if err != nil {
			return fail(EXIT_FAILURE, "cannot create a private Lean directory: %v", err)
		}
		ctx.olean_dir = scratch
	}
	defer if private_modules {
		os.remove_all(ctx.olean_dir)
	}
	lean_path := os.get_env_alloc("LEAN_PATH", context.allocator)
	os.set_env("LEAN_PATH", fmt.aprintf("%s%c%s", ctx.olean_dir, PATH_SEP, lean_path) if lean_path != "" else ctx.olean_dir)

	switch command {
	case "olean":
		if code := lean_build_imports(&ctx, file); code != 0 {
			return code
		}
		rel := strings.trim_prefix(strings.trim_prefix(file, fmt.aprintf("%s/", ctx.src_root)), "./")
		if is_absolute(rel) || strings.contains(join_path("/", rel), "/../") || !strings.has_suffix(rel, ".lean") || !os.is_file(join_path(ctx.src_root, rel)) {
			fmt.eprintfln("%s is not under RAVEN_LEAN_SRC=%s", file, ctx.src_root)
			return EXIT_USAGE
		}
		if code := lean_build_module(&ctx, rel); code != 0 {
			return code
		}
		return publish_oleans(output, ctx.olean_dir)
	case "prove", "audit":
		// Proof checking accepts any readable Lean file (as in Stage 1).
		if code := lean_build_imports(&ctx, file); code != 0 {
			return code
		}
		if command == "prove" {
			if code := run({"lean", "-DwarningAsError=true", file}); code != 0 {
				return code
			}
		}
		return run({"python", AUDIT, "axioms", file})
	}

	// build / run / bindings: generated bindings and libraries need a well-formed module path.
	module := strings.trim_prefix(file, "./")
	if !strings.has_suffix(module, ".lean") {
		fmt.eprintfln("Lean file must end in .lean: %s", file)
		return EXIT_USAGE
	}
	module = strings.trim_suffix(module, ".lean")
	if !valid_module_path(module) {
		fmt.eprintfln("Use a relative module path with alphanumeric names: %s", file)
		return EXIT_USAGE
	}

	out := env_or("RAVEN_LEAN_OUT", ".raven")
	lib := env_or("RAVEN_LEAN_LIB", "raven")
	package_name := env_or("RAVEN_LEAN_PACKAGE", "lean_odin")
	checked_in := env_or("RAVEN_LEAN_BINDINGS", "lean-odin/lean.odin")
	if !mkdir_p(out) {
		return fail(EXIT_FAILURE, "cannot create %s", out)
	}
	c_file := join_path(out, fmt.aprintf("%s.c", lib))
	exports := join_path(out, fmt.aprintf("%s.exports.json", lib))
	bindings := join_path(out, fmt.aprintf("%s.odin", lib))

	// The proofs must hold before anything is generated from them.
	if code := run({"lean", "-DwarningAsError=true", file}); code != 0 {
		return code
	}
	if code := run({"python", AUDIT, "axioms", file}); code != 0 {
		return code
	}
	if code := run({"python", AUDIT, "exports", file, exports}); code != 0 {
		return code
	}
	// A scratch source can live outside the checkout through the .raven link.
	compile := []string{"lean", "-DwarningAsError=true", "-c", c_file, file}
	if strings.has_prefix(module, ".raven/") {
		compile = {"lean", "-DwarningAsError=true", "--root=.raven", "-c", c_file, file}
	}
	if code := run(compile); code != 0 {
		return code
	}
	{
		f, open_err := os.open(bindings, {.Write, .Create, .Trunc})
		if open_err != nil {
			return fail(EXIT_FAILURE, "cannot write %s: %v", bindings, open_err)
		}
		code := run({"python", "lean-odin/bindings.py", c_file, exports, package_name, lib}, stdout = f)
		os.close(f)
		if code != 0 {
			return code
		}
	}
	if command == "bindings" {
		if err := os.copy_file(checked_in, bindings); err != nil {
			return fail(EXIT_FAILURE, "cannot update %s: %v", checked_in, err)
		}
		return 0
	}
	{
		old, old_ok := read_text(checked_in)
		new_text, new_ok := read_text(bindings)
		if !old_ok || !new_ok || old != new_text {
			if _, have_diff := find_tool("diff"); have_diff {
				run({"diff", "-u", checked_in, bindings})
			}
			fmt.eprintfln("Review ABI changes and run raven-lean bindings (stale: %s)", checked_in)
			return 1
		}
	}

	// The module initializer must be unique in the generated C.
	c_text, _ := read_text(c_file)
	init_name := ""
	matches := 0
	INIT_PREFIX :: "LEAN_EXPORT lean_object* initialize_"
	for line in strings.split_lines(c_text) {
		if !strings.has_prefix(line, INIT_PREFIX) {
			continue
		}
		after := line[len("LEAN_EXPORT lean_object* "):]
		paren := strings.index_byte(after, '(')
		if paren < 0 || !strings.has_prefix(after[paren:], "(uint8_t") {
			continue
		}
		name := after[:paren]
		valid := len(name) > len("initialize_")
		for c in transmute([]byte)name {
			if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
				valid = false
			}
		}
		if valid {
			init_name = name
			matches += 1
		}
	}
	if matches != 1 {
		return fail(EXIT_FAILURE, "Cannot find the module initializer in %s", c_file)
	}

	prefix_out, prefix_code := run_capture({"lean", "--print-prefix"})
	prefix := strings.trim_space(prefix_out)
	if prefix_code != 0 || prefix == "" {
		return fail(EXIT_FAILURE, "`lean --print-prefix` failed")
	}
	lean_lib := fmt.aprintf("%s/lib/lean", prefix)
	ext := "dylib" when ODIN_OS == .Darwin else "so"
	out_abs := absolute(out)
	cc := make([dynamic]string)
	append(
		&cc,
		"cc",
		fmt.aprintf("-I%s/include", prefix),
		"-shared",
		"-fPIC",
		fmt.aprintf("-DRAVEN_MODULE=%s", init_name),
		fmt.aprintf("-DRAVEN_LIB=%s", lib),
		c_file,
		"lean-odin/runtime.c",
		fmt.aprintf("-L%s", lean_lib),
		"-lleanshared",
		fmt.aprintf("-Wl,-rpath,%s", lean_lib),
	)
	// The runtime symbols are suffixed with the library name so that several libraries can
	// live in one process. On ELF, -Bsymbolic keeps each library's internal (unprefixed l_*)
	// references bound to its own definitions.
	when ODIN_OS != .Darwin {
		append(&cc, "-Wl,-Bsymbolic")
	}
	append(&cc, "-o", join_path(out_abs, fmt.aprintf("lib%s.%s", lib, ext)))
	if code := run(cc[:]); code != 0 {
		return code
	}

	package_dir := rest[1] if len(rest) > 1 && rest[1] != "" else "src"
	bin := env_or("RAVEN_LEAN_BIN", join_path(out, "app"))
	// The quotes are part of the linker flag text: odin hands it to the system linker command.
	linker := fmt.aprintf("-extra-linker-flags:-L\"%s\" -Wl,-rpath,\"%s\"", out_abs, out_abs)
	if code := run({"odin", "build", package_dir, fmt.aprintf("-out:%s", bin), linker}); code != 0 {
		return code
	}
	if command == "run" {
		return run({bin})
	}
	return 0
}
