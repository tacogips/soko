#+build darwin
package objectfs

// Thin libSystem bindings. Every call is directory-relative (`*at`) so no joined path is ever
// handed back to the OS. Types are fixed-width and follow the macOS 64-bit-inode ABI.
// Variadic C functions (`openat`, `fcntl`) are declared with #c_vararg because Apple arm64
// passes variadic arguments on the stack, so a plain fixed-arity declaration would be wrong.

import "core:c"

foreign import libsystem "system:System.framework"

AT_FDCWD :: c.int(-2)
AT_SYMLINK_NOFOLLOW :: c.int(0x0020)
AT_REMOVEDIR :: c.int(0x0080)

O_RDONLY :: c.int(0x0000)
O_WRONLY :: c.int(0x0001)
O_NONBLOCK :: c.int(0x0004)
O_NOFOLLOW :: c.int(0x0100)
O_CREAT :: c.int(0x0200)
O_EXCL :: c.int(0x0800)
O_DIRECTORY :: c.int(0x100000)
O_CLOEXEC :: c.int(0x1000000)

F_DUPFD_CLOEXEC :: c.int(67)

EPERM :: c.int(1)
ENOENT :: c.int(2)
EINTR :: c.int(4)
ENXIO :: c.int(6)
ENOMEM :: c.int(12)
EACCES :: c.int(13)
EEXIST :: c.int(17)
ENOTDIR :: c.int(20)
EISDIR :: c.int(21)
EROFS :: c.int(30)
ELOOP :: c.int(62)
ENAMETOOLONG :: c.int(63)
EOPNOTSUPP :: c.int(45)

S_IFMT :: u16(0o170000)
S_IFREG :: u16(0o100000)
S_IFDIR :: u16(0o040000)
S_IFLNK :: u16(0o120000)

Timespec :: struct {
	sec:  i64,
	nsec: i64,
}

// struct stat with 64-bit inode numbers (144 bytes on Darwin).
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

// struct dirent with 64-bit inode numbers.
Dirent :: struct {
	ino:     u64,
	seekoff: u64,
	reclen:  u16,
	namlen:  u16,
	type:    u8,
	name:    [1024]u8,
}

Dir_Stream :: distinct rawptr

when ODIN_ARCH == .amd64 {
	LN_FSTAT :: "fstat$INODE64"
	LN_FSTATAT :: "fstatat$INODE64"
	LN_FDOPENDIR :: "fdopendir$INODE64"
	LN_READDIR :: "readdir$INODE64"
} else {
	LN_FSTAT :: "fstat"
	LN_FSTATAT :: "fstatat"
	LN_FDOPENDIR :: "fdopendir"
	LN_READDIR :: "readdir"
}

@(default_calling_convention = "c")
foreign libsystem {
	@(link_name = "__error")
	sys_errno_location :: proc() -> ^c.int ---
	@(link_name = "openat")
	sys_openat :: proc(fd: c.int, path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "fcntl")
	sys_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "close")
	sys_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "read")
	sys_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "write")
	sys_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "pread")
	sys_pread :: proc(fd: c.int, buf: rawptr, n: uint, offset: i64) -> int ---
	@(link_name = "fsync")
	sys_fsync :: proc(fd: c.int) -> c.int ---
	@(link_name = LN_FSTAT)
	sys_fstat :: proc(fd: c.int, st: ^Stat) -> c.int ---
	@(link_name = LN_FSTATAT)
	sys_fstatat :: proc(fd: c.int, path: cstring, st: ^Stat, flag: c.int) -> c.int ---
	@(link_name = "mkdirat")
	sys_mkdirat :: proc(fd: c.int, path: cstring, mode: u16) -> c.int ---
	@(link_name = "unlinkat")
	sys_unlinkat :: proc(fd: c.int, path: cstring, flag: c.int) -> c.int ---
	@(link_name = "renameat")
	sys_renameat :: proc(from_fd: c.int, from: cstring, to_fd: c.int, to: cstring) -> c.int ---
	@(link_name = LN_FDOPENDIR)
	sys_fdopendir :: proc(fd: c.int) -> Dir_Stream ---
	@(link_name = LN_READDIR)
	sys_readdir :: proc(dir: Dir_Stream) -> ^Dirent ---
	@(link_name = "closedir")
	sys_closedir :: proc(dir: Dir_Stream) -> c.int ---
	@(link_name = "arc4random_buf")
	sys_arc4random_buf :: proc(buf: rawptr, n: uint) ---
}

last_errno :: proc() -> c.int {
	return sys_errno_location()^
}

clear_errno :: proc() {
	sys_errno_location()^ = 0
}

is_reg :: proc(st: Stat) -> bool {
	return (st.mode & S_IFMT) == S_IFREG
}

is_dir :: proc(st: Stat) -> bool {
	return (st.mode & S_IFMT) == S_IFDIR
}

is_lnk :: proc(st: Stat) -> bool {
	return (st.mode & S_IFMT) == S_IFLNK
}
