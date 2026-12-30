// Package testdir is test support: the directory in which native tests put their files.
package testdir

import "core:fmt"
import "core:os"

ENV :: "RAVEN_OUTPUT_DIR"

// root returns the absolute directory named by RAVEN_OUTPUT_DIR or exits with code 2.
// lifetime: the caller's allocator owns the result.
root :: proc(allocator := context.temp_allocator) -> string {
	path, found := os.lookup_env(ENV, allocator)
	if !found || !os.is_absolute_path(path) {
		fmt.eprintln("testdir: RAVEN_OUTPUT_DIR must name an absolute directory; run: mise exec -- raven builds run -- odin test PACKAGE ...")
		os.exit(2)
	}
	return path
}
