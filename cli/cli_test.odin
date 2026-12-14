package main

import "core:testing"

@(test)
test_alias_dispatch :: proc(t: ^testing.T) {
	tool, ok := alias_tool("raven-ir")
	testing.expect(t, ok && tool == "ir")
	tool, ok = alias_tool("raven-lean.exe")
	testing.expect(t, ok && tool == "lean")
	tool, ok = alias_tool("raven-quint")
	testing.expect(t, ok && tool == "quint")
	_, ok = alias_tool("raven")
	testing.expect(t, !ok)
	_, ok = alias_tool("raven-ir-extra")
	testing.expect(t, !ok)
}

@(test)
test_basename_dirname :: proc(t: ^testing.T) {
	testing.expect_value(t, basename("a/b/c"), "c")
	testing.expect_value(t, basename("a/b/c/"), "c")
	testing.expect_value(t, basename("c"), "c")
	testing.expect_value(t, basename("my pkg/dir x"), "dir x")
	testing.expect_value(t, dirname("a/b/c"), "a/b")
	testing.expect_value(t, dirname("c"), ".")
	testing.expect_value(t, dirname("/c"), "/")
}

@(test)
test_split_flags :: proc(t: ^testing.T) {
	got := split_flags(`-collection:a=/x  "-collection:b=/with space"  'q r'`)
	testing.expect_value(t, len(got), 3)
	if len(got) == 3 {
		testing.expect_value(t, got[0], "-collection:a=/x")
		testing.expect_value(t, got[1], "-collection:b=/with space")
		testing.expect_value(t, got[2], "q r")
	}
	testing.expect_value(t, len(split_flags("   ")), 0)
	testing.expect_value(t, len(split_flags("")), 0)
}

@(test)
test_positive_int :: proc(t: ^testing.T) {
	testing.expect(t, is_positive_int("1"))
	testing.expect(t, is_positive_int("120"))
	testing.expect(t, !is_positive_int("0"))
	testing.expect(t, !is_positive_int("01"))
	testing.expect(t, !is_positive_int(""))
	testing.expect(t, !is_positive_int("-3"))
	testing.expect(t, !is_positive_int("1x"))
}

@(test)
test_ir_check_operands :: proc(t: ^testing.T) {
	// Option values and options are not sources; the trailing operand of check-quint is not.
	got := ir_check_operands("extract-quint", {"--checked", "--module", "M", "pkg a", "-o", "out file.qnt"})
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {testing.expect_value(t, got[0], "pkg a")}

	got = ir_check_operands("check-quint", {"--fragment=advanced", "--quint-bound", "sum=8", "pkg", "spec.qnt", "--checked"})
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {testing.expect_value(t, got[0], "pkg")}

	got = ir_check_operands("check-lean", {"a", "b", "out.lean"})
	testing.expect_value(t, len(got), 2)

	got = ir_check_operands("check", {"a", "b", "c.odin"})
	testing.expect_value(t, len(got), 3)

	got = ir_check_operands("lean-vectors", {"--import", "Mod", "--seed", "3", "--count", "9", "--native", "native out", "--native-import", "raven:packages/foo", "pkg", "-o", "x"})
	testing.expect_value(t, len(got), 1)
}

@(test)
test_ir_commands :: proc(t: ^testing.T) {
	for c in ([]string{"check", "dump", "obligations", "bounds", "extract-quint", "check-quint", "quint-vectors", "extract-lean", "check-lean", "lean-vectors"}) {
		testing.expect(t, ir_is_command(c), c)
	}
	testing.expect(t, !ir_is_command("bogus"))
	testing.expect(t, !ir_is_command("build-worker"))
}

@(test)
test_parse_import :: proc(t: ^testing.T) {
	m, ok := parse_import("import proofs.extracted.GateController")
	testing.expect(t, ok && m == "proofs.extracted.GateController")
	m, ok = parse_import("import\tStd.Data -- note")
	testing.expect(t, ok && m == "Std.Data")
	_, ok = parse_import("importFoo")
	testing.expect(t, !ok)
	// Lean accepts leading blanks; an unrecognised line used to leave a stale .olean in use (F6)
	m, ok = parse_import(" import proofs.extracted.GateController")
	testing.expect(t, ok && m == "proofs.extracted.GateController")
	m, ok = parse_import("\timport  Foo.Bar")
	testing.expect(t, ok && m == "Foo.Bar")
	m, ok = parse_import("public import all Foo")
	testing.expect(t, ok && m == "Foo")
	_, ok = parse_import("import ")
	testing.expect(t, !ok)
	_, ok = parse_import("-- import Foo")
	testing.expect(t, !ok)
}

@(test)
test_valid_module_path :: proc(t: ^testing.T) {
	testing.expect(t, valid_module_path("proofs/Verified"))
	testing.expect(t, valid_module_path(".raven/Gen/X1"))
	testing.expect(t, !valid_module_path("1abc"))
	testing.expect(t, !valid_module_path("a//b"))
	testing.expect(t, !valid_module_path("a/"))
	testing.expect(t, !valid_module_path("a b/c"))
	testing.expect(t, !valid_module_path("a-b"))
	testing.expect(t, !valid_module_path("../x"))
	testing.expect(t, !valid_module_path(""))
}

@(test)
test_tool_env_name :: proc(t: ^testing.T) {
	testing.expect_value(t, tool_env_name("quint"), "RAVEN_TOOL_QUINT")
	testing.expect_value(t, tool_env_name("raven-ir"), "RAVEN_TOOL_RAVEN_IR")
}

@(test)
test_fnv_separates_fields :: proc(t: ^testing.T) {
	a := fnv_new()
	fnv_string(&a, "ab")
	fnv_string(&a, "c")
	b := fnv_new()
	fnv_string(&b, "a")
	fnv_string(&b, "bc")
	testing.expect(t, a.h != b.h)
}
