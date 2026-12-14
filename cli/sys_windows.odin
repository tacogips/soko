#+build windows
package main

import "core:os"

wait_exit_code :: proc(process: os.Process) -> (code: int, ok: bool) {
	state, err := os.process_wait(process)
	if err != nil {
		return 0, false
	}
	return exit_code_of(state), true
}

is_executable_file :: proc(path: string) -> bool {
	return os.is_file(path)
}
