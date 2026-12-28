#+build darwin
package disk

import "core:c"
import p "core:sys/posix"

Sync_Proc :: #type proc(user: rawptr, fd: c.int) -> c.int // returns errno or zero

@(private)
F_FULLFSYNC :: 51

@(private)
full :: proc(_: rawptr, fd: c.int) -> c.int {
	if p.fcntl(p.FD(fd), transmute(p.FCNTL_Cmd)c.int(F_FULLFSYNC)) == 0 { return 0 }
	return c.int(p.get_errno())
}

@(private)
plain :: proc(_: rawptr, fd: c.int) -> c.int {
	if p.fsync(p.FD(fd)) == .OK { return 0 }
	return c.int(p.get_errno())
}

@(private)
retry :: proc(fd: c.int, call: Sync_Proc, user: rawptr) -> c.int {
	for {
		e := call(user, fd)
		if e != p.EINTR { return e }
	}
}

@(private)
sync_with :: proc(fd: c.int, flush, fallback: Sync_Proc, user: rawptr) -> c.int {
	e := retry(fd, flush, user)
	if e == p.ENOTSUP || e == p.ENOTTY || e == p.EINVAL {
		return retry(fd, fallback, user)
	}
	return e
}

sync_full :: proc(fd: c.int) -> c.int {
	return sync_with(fd, full, plain, nil)
}

Climb :: struct {
	fd: c.int, // owned while active
	dev: p.dev_t,
	ino: p.ino_t,
	level: int,
	active: bool,
}

Climb_Step :: enum {Up, Boundary, Failed}

@(private)
open_dir :: proc(parent: c.int, name: cstring) -> (p.FD, c.int) {
	for {
		fd := p.openat(p.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd >= 0 { return fd, 0 }
		e := p.get_errno()
		if e != .EINTR { return -1, c.int(e) }
	}
}

@(private)
identity :: proc(fd: p.FD) -> (p.stat_t, c.int) {
	st: p.stat_t
	for p.fstat(fd, &st) != .OK {
		e := p.get_errno()
		if e != .EINTR { return {}, c.int(e) }
	}
	return st, 0
}

climb_begin :: proc(parent: c.int) -> (Climb, c.int) {
	fd, e := open_dir(parent, ".")
	if e != 0 { return {}, e }
	st, se := identity(fd)
	if se != 0 {
		p.close(fd)
		return {}, se
	}
	return {fd = c.int(fd), dev = st.st_dev, ino = st.st_ino, active = true}, 0
}

climb_up :: proc(climb: ^Climb) -> (Climb_Step, c.int) {
	if !climb.active { return .Failed, p.EBADF }
	up, e := open_dir(climb.fd, "..")
	if e != 0 { return .Failed, e }
	st, se := identity(up)
	if se != 0 {
		p.close(up)
		return .Failed, se
	}
	if st.st_dev != climb.dev || st.st_ino == climb.ino {
		if p.close(up) != .OK { return .Failed, c.int(p.get_errno()) }
		return .Boundary, 0
	}
	old := climb.fd
	climb.fd = c.int(up)
	climb.ino = st.st_ino
	climb.level += 1
	if p.close(p.FD(old)) != .OK { return .Failed, c.int(p.get_errno()) }
	return .Up, 0
}

climb_end :: proc(climb: ^Climb) -> c.int {
	if !climb.active { return 0 }
	climb.active = false
	if p.close(p.FD(climb.fd)) != .OK { return c.int(p.get_errno()) }
	return 0
}
