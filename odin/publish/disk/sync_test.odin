#+test
#+build darwin
package disk

import "core:c"
import "core:fmt"
import "core:os"
import p "core:sys/posix"
import "core:strings"
import "core:testing"

Calls :: struct {
	result: c.int,
	full_calls, plain_calls, interruptions: int,
}

@(test)
sync_fallback_and_retry :: proc(t: ^testing.T) {
	flush :: proc(user: rawptr, _: c.int) -> c.int {
		calls := (^Calls)(user)
		calls.full_calls += 1
		if calls.full_calls <= calls.interruptions { return p.EINTR }
		return calls.result
	}
	fallback :: proc(user: rawptr, _: c.int) -> c.int {
		calls := (^Calls)(user)
		calls.plain_calls += 1
		return p.EINTR if calls.plain_calls == 1 else 0
	}
	for e in ([]c.int{p.ENOTSUP, p.ENOTTY, p.EINVAL, p.EIO, 0}) {
		calls := Calls{result = e, interruptions = 2}
		want_fallback := e != p.EIO && e != 0
		testing.expect_value(t, sync_with(0, flush, fallback, &calls), c.int(p.EIO) if e == p.EIO else 0)
		testing.expect_value(t, calls.full_calls, 3)
		testing.expect_value(t, calls.plain_calls, 2 if want_fallback else 0)
	}
}

@(test)
sync_and_traverse_real_directories :: proc(t: ^testing.T) {
	dir, e := os.make_directory_temp(".raven", "publish-disk-*", context.temp_allocator)
	if !testing.expect_value(t, e, os.Error(nil)) { return }
	defer os.remove_all(dir)
	child := fmt.tprintf("%s/a/b", dir)
	if !testing.expect(t, os.make_directory_all(child) == nil) { return }
	name, ne := strings.clone_to_cstring(dir, context.temp_allocator)
	if !testing.expect(t, ne == nil) { return }
	root, re := open_dir(c.int(p.AT_FDCWD), name)
	if !testing.expect_value(t, re, c.int(0)) { return }
	defer p.close(root)
	parent, pe := open_dir(c.int(root), "a")
	if !testing.expect_value(t, pe, c.int(0)) { return }
	defer p.close(parent)
	fd, fe := open_dir(c.int(parent), "b")
	if !testing.expect_value(t, fe, c.int(0)) { return }
	defer p.close(fd)

	file := p.openat(fd, "file", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, file >= 0) { return }
	testing.expect_value(t, sync_full(c.int(file)), c.int(0))
	testing.expect_value(t, p.close(file), p.result.OK)
	testing.expect_value(t, sync_full(-1), c.int(p.EBADF))
	testing.expect_value(t, sync_full(c.int(fd)), c.int(0))

	climb, ce := climb_begin(c.int(fd))
	if !testing.expect_value(t, ce, c.int(0)) { return }
	defer climb_end(&climb)
	for expected in ([]p.FD{parent, root}) {
		st, _ := identity(expected)
		step, err := climb_up(&climb)
		testing.expect_value(t, err, c.int(0))
		testing.expect_value(t, step, Climb_Step.Up)
		testing.expect_value(t, climb.ino, st.st_ino)
	}
	step := Climb_Step.Up
	for _ in 0 ..< 64 {
		step, ce = climb_up(&climb)
		if step != .Up { break }
	}
	testing.expect_value(t, ce, c.int(0))
	testing.expect_value(t, step, Climb_Step.Boundary)
	testing.expect_value(t, climb_end(&climb), c.int(0))
	testing.expect_value(t, climb_end(&climb), c.int(0))
}
