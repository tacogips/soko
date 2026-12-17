package main

// raven: one native binary for the raven toolchain.
//
//   raven ir|lean|quint ARGS...   tool subcommands
//   raven verify                  quint check, quint verify (tlc), quint test, lean run
//   raven self-link [DIR]         create the raven-ir / raven-lean / raven-quint aliases
//   raven-ir, raven-lean, raven-quint   the same binary invoked under an alias name
//
// No shell is involved anywhere: external tools (odin, lean, quint, python, cc, ...) are
// spawned with argument arrays and their exit codes are propagated unchanged.

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

ROOT_USAGE :: `raven verify | quint --help | lean --help | ir --help
raven install [DIR]     copy this binary to DIR/raven (default bin) and link the aliases there
raven self-link [DIR]   create raven-ir, raven-lean, raven-quint next to the binary (or in DIR)
raven builds path|prepare|migrate   manage the current checkout’s verification output
raven version`

VERSION :: "raven-cli 1"

ALIASES := [?]string{"raven-ir", "raven-lean", "raven-quint"}

// Maps an invocation name (argv[0] basename) to the tool it stands for.
alias_tool :: proc(name: string) -> (tool: string, ok: bool) {
	n := strings.trim_suffix(name, ".exe")
	if n == "raven-ir" {return "ir", true}
	if n == "raven-lean" {return "lean", true}
	if n == "raven-quint" {return "quint", true}
	return "", false
}

// Share the bootstrap path resolver with mise. Isolated Python never imports
// modules from the caller's checkout. Existing builds need no helper process.
build_paths :: proc(action: string) -> int {
	script :: #load("build_paths.py", string)
	// macOS can put its pre-tomllib /usr/bin/python3 ahead of mise.
	python, found := find_tool("python3.13")
	if !found {python = "python3"}
	args := []string{python, "-I", "-B", "-c", script, "--project", ".", ""}
	switch action {
	case "path": args[7] = "--print-path"
	case "prepare": return run(args[:7])
	case "migrate": args[7] = "--migrate"
	case: return fail(EXIT_USAGE, "expected builds path, prepare or migrate")
	}
	return run(args)
}

run_tool :: proc(tool: string, args: []string) -> int {
	switch tool {
	case "ir":
		return cmd_ir(args)
	case "lean":
		return cmd_lean(args)
	case "quint":
		return cmd_quint(args)
	}
	return EXIT_USAGE
}

cmd_verify :: proc() -> int {
	steps := [?][]string {
		{"check"},
		{"verify", "specs/counter.qnt", "--backend", "tlc", "--invariant", "safe"},
	}
	for step in steps {
		if code := cmd_quint(step); code != 0 {
			return code
		}
	}
	if code := cmd_quint({"test"}); code != 0 {
		return code
	}
	return cmd_lean({"run"})
}

// Creates the alias names next to the running binary: relative symlinks, or copies where
// symlinks are unavailable.
cmd_self_link :: proc(args: []string) -> int {
	exe, err := os.get_executable_path(context.allocator)
	if err != nil {
		return fail(EXIT_FAILURE, "cannot locate the running binary: %v", err)
	}
	dir := args[0] if len(args) > 0 else dirname(exe)
	return link_aliases(dir, exe)
}

// Bootstrap without a shell: copies the running binary to DIR/raven (default bin/) and
// links the aliases to that copy. `odin build` does not create its output directory, so
// the build task compiles next to the sources and lets the binary install itself.
cmd_install :: proc(args: []string) -> int {
	exe, err := os.get_executable_path(context.allocator)
	if err != nil {
		return fail(EXIT_FAILURE, "cannot locate the running binary: %v", err)
	}
	dir := args[0] if len(args) > 0 else "bin"
	if !mkdir_p(dir) {
		return fail(EXIT_FAILURE, "cannot create %s", dir)
	}
	dest := join_path(dir, "raven")
	if absolute(dest) != exe {
		tmp := fmt.aprintf("%s.new.%d", dest, os.get_pid())
		defer os.remove(tmp)
		if copy_err := os.copy_file(tmp, exe); copy_err != nil {
			return fail(EXIT_FAILURE, "cannot write %s: %v", tmp, copy_err)
		}
		if chmod_err := os.chmod(tmp, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}); chmod_err != nil {
			return fail(EXIT_FAILURE, "cannot make %s executable: %v", tmp, chmod_err)
		}
		if rename_err := os.rename(tmp, dest); rename_err != nil {
			return fail(EXIT_FAILURE, "cannot publish %s: %v", dest, rename_err)
		}
	}
	return link_aliases(dir, absolute(dest))
}

link_aliases :: proc(dir, exe: string) -> int {
	target := basename(exe)
	if !mkdir_p(dir) {
		return fail(EXIT_FAILURE, "cannot create %s", dir)
	}
	for alias in ALIASES {
		path := join_path(dir, alias)
		os.remove(path)
		link_target := target if absolute(dir) == dirname(exe) else exe
		if os.symlink(link_target, path) != nil {
			if copy_err := os.copy_file(path, exe); copy_err != nil {
				return fail(EXIT_FAILURE, "cannot create %s: %v", path, copy_err)
			}
		}
	}
	return 0
}

dispatch :: proc(argv: []string) -> int {
	if len(argv) == 0 {
		return EXIT_USAGE
	}
	if tool, ok := alias_tool(basename(argv[0])); ok {
		return run_tool(tool, argv[1:])
	}
	args := argv[1:]
	sub := args[0] if len(args) > 0 else "help"
	switch sub {
	case "", "help", "--help":
		fmt.println(ROOT_USAGE)
		return 0
	case "version", "--version":
		fmt.println(VERSION)
		return 0
	case "ir", "lean", "quint":
		return run_tool(sub, args[1:])
	case "builds":
		if len(args) != 2 {return fail(EXIT_USAGE, "expected builds path, prepare or migrate")}
		return build_paths(args[1])
	case "verify":
		return cmd_verify()
	case "self-link":
		return cmd_self_link(args[1:])
	case "install":
		return cmd_install(args[1:])
	}
	if tool, ok := alias_tool(sub); ok {
		return run_tool(tool, args[1:])
	}
	fmt.eprintln(ROOT_USAGE)
	return EXIT_USAGE
}

main :: proc() {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	code := dispatch(os.args)
	virtual.arena_destroy(&arena)
	os.exit(code)
}
