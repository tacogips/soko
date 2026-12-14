package main

// raven-quint: typecheck, simulate and replay Quint specs, codegen, shrink, verify.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

QUINT_USAGE :: `raven-quint check|simulate|test [spec [invariant [traces [steps [seed]]]]]
raven-quint replay TRACE...
raven-quint shrink TRACE NEW_FILE [--runner BIN]
raven-quint verify SPEC [quint verify options]
raven-quint codegen MANIFEST...        generate typed Odin decoders from the typechecked Quint IR
raven-quint check-codegen MANIFEST...  fail if generated files are stale or edited
RAVEN_RUNNER=<package dir> selects the replay runner package (default: replay)`

// Builds the runner package and returns the binary path. The default package keeps its
// Stage 1 output path .raven/replay.
build_runner :: proc() -> (bin: string, code: int) {
	pkg := os.get_env_alloc("RAVEN_RUNNER", context.allocator)
	if pkg == "" {
		pkg = "replay"
	}
	if !mkdir_p(".raven") {
		return "", fail(EXIT_FAILURE, "cannot create .raven")
	}
	bin = ".raven/replay" if pkg == "replay" else fmt.aprintf(".raven/runner_%s", basename(pkg))
	code = run({"odin", "build", pkg, fmt.aprintf("-out:%s", bin)})
	return
}

cmd_quint :: proc(args: []string) -> int {
	cmd := args[0] if len(args) > 0 else "help"
	rest := args[1:] if len(args) > 0 else args
	// `${1:-default}`: a missing or empty argument selects the default.
	arg_or :: proc(rest: []string, i: int, def: string) -> string {
		return rest[i] if i < len(rest) && rest[i] != "" else def
	}
	spec := arg_or(rest, 0, "specs/counter.qnt")

	switch cmd {
	case "", "help", "--help":
		fmt.println(QUINT_USAGE)
		return 0
	case "check":
		return run({"quint", "typecheck", spec})
	case "verify":
		argv := make([dynamic]string)
		append(&argv, "quint", "verify")
		append(&argv, ..rest)
		return run(argv[:])
	case "codegen", "check-codegen":
		if len(rest) == 0 {
			fmt.eprintln(QUINT_USAGE)
			return EXIT_USAGE
		}
		mode := "generate" if cmd == "codegen" else "check"
		for manifest in rest {
			if code := run({"python", "quint-odin/codegen.py", mode, manifest}); code != 0 {
				return code
			}
		}
		return 0
	case "shrink":
		if len(rest) < 2 {
			fmt.eprintln(QUINT_USAGE)
			return EXIT_USAGE
		}
		if slice.contains(rest, "--runner") {
			argv := make([dynamic]string)
			append(&argv, "python", "quint-odin/shrink.py")
			append(&argv, ..rest)
			return run(argv[:])
		}
		if len(rest) != 2 {
			fmt.eprintln(QUINT_USAGE)
			return EXIT_USAGE
		}
		bin, code := build_runner()
		if code != 0 {
			return code
		}
		argv := make([dynamic]string)
		append(&argv, "python", "quint-odin/shrink.py")
		append(&argv, ..rest)
		return run(argv[:], extra_env = {fmt.aprintf("RAVEN_RUNNER_BIN=%s", bin)})
	case "replay":
		if len(rest) == 0 {
			fmt.eprintln(QUINT_USAGE)
			return EXIT_USAGE
		}
		bin, code := build_runner()
		if code != 0 {
			return code
		}
		argv := make([dynamic]string)
		append(&argv, bin)
		append(&argv, ..rest)
		return run(argv[:])
	case "simulate", "test":
	case:
		fmt.eprintln(QUINT_USAGE)
		return EXIT_USAGE
	}

	invariant := arg_or(rest, 1, "safe")
	count_s := arg_or(rest, 2, "10")
	steps_s := arg_or(rest, 3, "30")
	seed := arg_or(rest, 4, "42")
	if !is_positive_int(count_s) || !is_positive_int(steps_s) {
		return fail(EXIT_USAGE, "traces and steps must be positive integers (got %q, %q)", count_s, steps_s)
	}
	count := 0
	for c in transmute([]byte)count_s {
		count = count * 10 + int(c - '0')
	}
	if !mkdir_p(".raven") {
		return fail(EXIT_FAILURE, "cannot create .raven")
	}
	dir, dir_err := os.make_directory_temp(".raven", "traces.", context.allocator)
	if dir_err != nil {
		return fail(EXIT_FAILURE, "cannot create a trace directory under .raven: %v", dir_err)
	}
	fmt.printfln("ITF directory %s (seed %s)", dir, seed)
	code := run(
		{
			"quint",
			"run",
			spec,
			"--backend",
			"typescript",
			"--invariant",
			invariant,
			"--max-samples",
			count_s,
			"--n-traces",
			count_s,
			"--max-steps",
			steps_s,
			"--seed",
			seed,
			"--out-itf",
			strings.concatenate({dir, "/{seq}.itf.json"}),
			"--verbosity",
			"1",
		},
	)
	if code != 0 {
		return code
	}
	infos, read_err := os.read_directory_by_path(dir, -1, context.allocator)
	if read_err != nil {
		return fail(EXIT_FAILURE, "cannot read %s: %v", dir, read_err)
	}
	files := make([dynamic]string)
	for info in infos {
		if strings.has_suffix(info.name, ".itf.json") {
			append(&files, fmt.aprintf("%s/%s", dir, info.name))
		}
	}
	if len(files) != count {
		fmt.eprintln("Incomplete trace set")
		return 1
	}
	if cmd == "test" {
		bin, build_code := build_runner()
		if build_code != 0 {
			return build_code
		}
		argv := make([dynamic]string)
		append(&argv, bin)
		append(&argv, ..sorted(files[:]))
		return run(argv[:])
	}
	return 0
}
