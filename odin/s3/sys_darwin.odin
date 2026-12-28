#+build darwin
package s3

// Thin libSystem bindings for staged downloads and upload snapshots. Only the
// calls this package needs; fixed-width types follow the macOS 64-bit-inode
// ABI (same layout as ../objectfs). Variadic `open` uses #c_vararg because
// Apple arm64 passes variadic arguments on the stack.

import "core:c"

foreign import libsystem "system:System.framework"

O_RDONLY :: c.int(0x0000)
O_WRONLY :: c.int(0x0001)
O_RDWR :: c.int(0x0002)
O_NONBLOCK :: c.int(0x0004)
O_NOFOLLOW :: c.int(0x0100)
O_CREAT :: c.int(0x0200)
O_EXCL :: c.int(0x0800)
O_CLOEXEC :: c.int(0x1000000)

EEXIST :: c.int(17)
EINTR :: c.int(4)
EWOULDBLOCK :: c.int(35)

LOCK_EX :: c.int(2)
LOCK_NB :: c.int(4)

S_IFMT :: u16(0o170000)
S_IFREG :: u16(0o100000)

Timespec :: struct {
	sec:  i64,
	nsec: i64,
}

Stat :: struct {
	dev:      i32,
	mode:     u16,
	nlink:    u16,
	ino:      u64,
	uid:      u32,
	gid:      u32,
	rdev:     i32,
	atim:     Timespec,
	mtim:     Timespec,
	ctim:     Timespec,
	birthtim: Timespec,
	size:     i64,
	blocks:   i64,
	blksize:  i32,
	flags:    u32,
	gen:      u32,
	lspare:   i32,
	qspare:   [2]i64,
}
#assert(size_of(Stat) == 144)

when ODIN_ARCH == .amd64 {
	LN_FSTAT :: "fstat$INODE64"
} else {
	LN_FSTAT :: "fstat"
}

@(default_calling_convention = "c")
foreign libsystem {
	@(link_name = "__error")
	sys_errno_location :: proc() -> ^c.int ---
	@(link_name = "open")
	sys_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "close")
	sys_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "read")
	sys_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "write")
	sys_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "pread")
	sys_pread :: proc(fd: c.int, buf: rawptr, n: uint, offset: i64) -> int ---
	@(link_name = "pwrite")
	sys_pwrite :: proc(fd: c.int, buf: rawptr, n: uint, offset: i64) -> int ---
	@(link_name = "fsync")
	sys_fsync :: proc(fd: c.int) -> c.int ---
	@(link_name = LN_FSTAT)
	sys_fstat :: proc(fd: c.int, st: ^Stat) -> c.int ---
	@(link_name = "mkdir")
	sys_mkdir :: proc(path: cstring, mode: u16) -> c.int ---
	@(link_name = "unlink")
	sys_unlink :: proc(path: cstring) -> c.int ---
	@(link_name = "rename")
	sys_rename :: proc(from: cstring, to: cstring) -> c.int ---
	@(link_name = "flock")
	sys_flock :: proc(fd: c.int, operation: c.int) -> c.int ---
	@(link_name = "arc4random_buf")
	sys_arc4random_buf :: proc(buf: rawptr, n: uint) ---
}

last_errno :: proc() -> c.int {
	return sys_errno_location()^
}
