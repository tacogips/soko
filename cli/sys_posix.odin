#+build !windows
package main

// POSIX-only primitives: exit status of a child (signal aware) and the execute-bit test.

import "core:os"
import "core:strings"
import "core:sys/posix"

// Waits for the child and returns the shell convention: its exit status, or 128+signal when
// a signal killed it. os.process_wait reports a signalled child through `exited`, so the
// raw wait status is read here instead.
wait_exit_code :: proc(process: os.Process) -> (code: int, ok: bool) {
	status: i32
	for {
		r := posix.waitpid(posix.pid_t(process.pid), &status, {})
		if r == posix.pid_t(process.pid) {
			break
		}
		if r == -1 && posix.errno() == .EINTR {
			continue
		}
		return 0, false
	}
	if posix.WIFSIGNALED(status) {
		return 128 + int(posix.WTERMSIG(status)), true
	}
	return int(posix.WEXITSTATUS(status)), true
}

// True when the current user may execute the regular file at `path`.
is_executable_file :: proc(path: string) -> bool {
	if !os.is_file(path) {
		return false
	}
	return posix.access(strings.clone_to_cstring(path), {.X_OK}) == .OK
}
