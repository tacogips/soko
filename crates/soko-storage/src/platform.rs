use std::{
    io,
    os::fd::{BorrowedFd, OwnedFd},
};

use crate::config::{ReadHintPolicy, SyncMode};
use rustix::fs::{AtFlags, Mode, OFlags};

pub const SEQUENTIAL_HINT_MIN_BYTES: u64 = 262_144;
pub const RANDOM_PREFETCH_MIN_BYTES: u64 = 4_096;
pub const PREFETCH_MAX_BYTES: u64 = 4_194_304;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EffectiveReadHint {
    None,
    Sequential {
        offset: u64,
        len: u64,
    },
    Random {
        offset: u64,
        len: u64,
        prefetch_len: u64,
    },
}

#[must_use]
pub fn classify_read_hint(
    policy: ReadHintPolicy,
    is_packed: bool,
    is_partial_range: bool,
    phys_offset: u64,
    slice_len: u64,
) -> EffectiveReadHint {
    if slice_len == 0 {
        return EffectiveReadHint::None;
    }
    match policy {
        ReadHintPolicy::Off => EffectiveReadHint::None,
        ReadHintPolicy::Sequential => EffectiveReadHint::Sequential {
            offset: phys_offset,
            len: slice_len,
        },
        ReadHintPolicy::Random => EffectiveReadHint::Random {
            offset: phys_offset,
            len: slice_len,
            prefetch_len: slice_len.min(PREFETCH_MAX_BYTES),
        },
        ReadHintPolicy::Auto => {
            if is_packed || is_partial_range {
                let prefetch_len = if slice_len >= RANDOM_PREFETCH_MIN_BYTES {
                    slice_len.min(PREFETCH_MAX_BYTES)
                } else {
                    0
                };
                EffectiveReadHint::Random {
                    offset: phys_offset,
                    len: slice_len,
                    prefetch_len,
                }
            } else if slice_len >= SEQUENTIAL_HINT_MIN_BYTES {
                EffectiveReadHint::Sequential {
                    offset: phys_offset,
                    len: slice_len,
                }
            } else {
                EffectiveReadHint::None
            }
        }
    }
}

pub trait PlatformIo: Send + Sync {
    fn preallocate(&self, _fd: BorrowedFd<'_>, _len: u64) -> io::Result<()> {
        Ok(())
    }
    fn clone_file_into_tmp(
        &self,
        _src_dir: BorrowedFd<'_>,
        _src_name: &str,
        _tmp_dir: BorrowedFd<'_>,
        _tmp_name: &str,
    ) -> io::Result<bool> {
        Ok(false)
    }
    fn openat_read_nocache(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        self.openat_read(dir, name)
    }
    fn openat_read_with_noatime(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        _use_noatime: bool,
    ) -> io::Result<OwnedFd> {
        self.openat_read(dir, name)
    }
    fn advise_read(&self, _fd: BorrowedFd<'_>, _hint: EffectiveReadHint, _apply_fd_mode: bool) {}
    fn openat_segment_rw(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        create: bool,
        _cold_write: bool,
    ) -> io::Result<OwnedFd> {
        let mut flags = OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW;
        if create {
            flags |= OFlags::CREATE | OFlags::EXCL;
        }
        rustix::fs::openat(dir, name, flags, Mode::RUSR | Mode::WUSR).map_err(Into::into)
    }
    fn pwrite_all(&self, fd: BorrowedFd<'_>, mut buf: &[u8], mut offset: u64) -> io::Result<()> {
        while !buf.is_empty() {
            let n = match rustix::io::pwrite(fd, buf, offset) {
                Ok(n) => n,
                Err(rustix::io::Errno::INTR) => continue,
                Err(error) => return Err(error.into()),
            };
            if n == 0 {
                return Err(io::ErrorKind::WriteZero.into());
            }
            offset = offset
                .checked_add(n as u64)
                .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
            buf = &buf[n..];
        }
        Ok(())
    }
    fn ftruncate_file(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()> {
        rustix::fs::ftruncate(fd, len).map_err(Into::into)
    }
    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()>;
    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()>;
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize>;
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd>;
    fn openat_create_tmp(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        cold_write: bool,
    ) -> io::Result<OwnedFd>;
    fn renameat_into_shard(
        &self,
        tmp: BorrowedFd<'_>,
        name: &str,
        shard: BorrowedFd<'_>,
        blob: &str,
    ) -> io::Result<()>;
    fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()>;
    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()>;
    fn copy_file_seam(&self, src: BorrowedFd<'_>, dst: BorrowedFd<'_>, len: u64)
    -> io::Result<u64>;
}

pub struct NativePlatformIo;

#[cfg(target_os = "macos")]
fn mac_fcntl(fd: BorrowedFd<'_>, command: libc::c_int, value: libc::c_int) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    // SAFETY: fd is borrowed for the duration of the fcntl call; these commands take an integer argument.
    let result = unsafe { libc::fcntl(fd.as_raw_fd(), command, value) };
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(target_os = "macos")]
fn mac_rdadvise(fd: BorrowedFd<'_>, offset: u64, len: u64) {
    use std::os::fd::AsRawFd;
    let Ok(ra_offset) = libc::off_t::try_from(offset) else {
        tracing::trace!(offset, "F_RDADVISE offset overflow ignored");
        return;
    };
    let Ok(ra_count) = libc::c_int::try_from(len) else {
        tracing::trace!(len, "F_RDADVISE count overflow ignored");
        return;
    };
    let advisory = libc::radvisory {
        ra_offset,
        ra_count,
    };
    // SAFETY: fd is borrowed for the duration of the fcntl call and `advisory` is a valid radvisory struct.
    let result = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_RDADVISE, &advisory) };
    if result == -1 {
        let err = io::Error::last_os_error();
        tracing::trace!(%err, offset, len, "F_RDADVISE hint ignored");
    }
}

#[cfg(target_os = "linux")]
fn linux_posix_fadvise(fd: BorrowedFd<'_>, offset: u64, len: u64, advice: libc::c_int) {
    use std::os::fd::AsRawFd;
    let Ok(off) = libc::off_t::try_from(offset) else {
        tracing::trace!(offset, "posix_fadvise offset overflow ignored");
        return;
    };
    let Ok(length) = libc::off_t::try_from(len) else {
        tracing::trace!(len, "posix_fadvise len overflow ignored");
        return;
    };
    // SAFETY: fd is borrowed for the duration of the posix_fadvise call.
    let rc = unsafe { libc::posix_fadvise(fd.as_raw_fd(), off, length, advice) };
    if rc != 0 {
        tracing::trace!(rc, offset, len, advice, "posix_fadvise hint ignored");
    }
}

fn unsupported(error: &io::Error) -> bool {
    matches!(error.raw_os_error(), Some(code) if code == libc::EOPNOTSUPP || code == libc::ENOTSUP || code == libc::EXDEV || code == libc::EINVAL || code == libc::ENOSYS)
}

impl PlatformIo for NativePlatformIo {
    fn preallocate(&self, fd: BorrowedFd<'_>, len: u64) -> io::Result<()> {
        use std::os::fd::AsRawFd;
        if len == 0 {
            return Ok(());
        }
        let length =
            i64::try_from(len).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        #[cfg(target_os = "linux")]
        let result =
            unsafe { libc::fallocate(fd.as_raw_fd(), libc::FALLOC_FL_KEEP_SIZE, 0, length) };
        #[cfg(target_os = "macos")]
        let result = {
            let mut store = libc::fstore_t {
                fst_flags: libc::F_ALLOCATECONTIG | libc::F_ALLOCATEALL,
                fst_posmode: libc::F_PEOFPOSMODE,
                fst_offset: 0,
                fst_length: length,
                fst_bytesalloc: 0,
            };
            let mut result =
                unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_PREALLOCATE, &mut store) };
            if result == -1 {
                store.fst_flags = libc::F_ALLOCATEALL;
                result = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_PREALLOCATE, &mut store) };
            }
            result
        };
        if result == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if unsupported(&error) {
            Ok(())
        } else {
            Err(error)
        }
    }
    fn clone_file_into_tmp(
        &self,
        src_dir: BorrowedFd<'_>,
        src_name: &str,
        tmp_dir: BorrowedFd<'_>,
        tmp_name: &str,
    ) -> io::Result<bool> {
        use std::{ffi::CString, os::fd::AsRawFd};
        let src_name =
            CString::new(src_name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        let tmp_name_c =
            CString::new(tmp_name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        #[cfg(target_os = "macos")]
        {
            let result = unsafe {
                libc::clonefileat(
                    src_dir.as_raw_fd(),
                    src_name.as_ptr(),
                    tmp_dir.as_raw_fd(),
                    tmp_name_c.as_ptr(),
                    0,
                )
            };
            if result == 0 {
                return Ok(true);
            }
            let error = io::Error::last_os_error();
            if unsupported(&error) {
                Ok(false)
            } else {
                Err(error)
            }
        }
        #[cfg(target_os = "linux")]
        {
            let src = rustix::fs::openat(
                src_dir,
                src_name.as_c_str(),
                OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
                Mode::empty(),
            )?;
            let dst = rustix::fs::openat(
                tmp_dir,
                tmp_name_c.as_c_str(),
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC | OFlags::NOFOLLOW,
                Mode::RUSR | Mode::WUSR,
            )?;
            let result = (|| -> io::Result<()> {
                if unsafe { libc::ioctl(dst.as_raw_fd(), 0x40049409, src.as_raw_fd()) } == 0 {
                    return Ok(());
                }
                let error = io::Error::last_os_error();
                if !unsupported(&error) {
                    return Err(error);
                }
                loop {
                    let n = unsafe {
                        libc::copy_file_range(
                            src.as_raw_fd(),
                            std::ptr::null_mut(),
                            dst.as_raw_fd(),
                            std::ptr::null_mut(),
                            1024 * 1024,
                            0,
                        )
                    };
                    if n == 0 {
                        return Ok(());
                    }
                    if n < 0 {
                        let error = io::Error::last_os_error();
                        if error.kind() == io::ErrorKind::Interrupted {
                            continue;
                        }
                        return Err(error);
                    }
                }
            })();
            drop(dst);
            match result {
                Ok(()) => Ok(true),
                Err(error) => {
                    self.unlinkat_file(tmp_dir, tmp_name)?;
                    if unsupported(&error) {
                        Ok(false)
                    } else {
                        Err(error)
                    }
                }
            }
        }
    }
    fn openat_read_nocache(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        let fd = self.openat_read(dir, name)?;
        #[cfg(target_os = "macos")]
        {
            use std::os::fd::AsFd;
            if let Err(error) = mac_fcntl(fd.as_fd(), libc::F_NOCACHE, 1) {
                tracing::trace!(%error, "F_NOCACHE hint ignored");
            }
        }
        Ok(fd)
    }
    fn openat_read_with_noatime(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        use_noatime: bool,
    ) -> io::Result<OwnedFd> {
        #[cfg(target_os = "linux")]
        if use_noatime {
            match rustix::fs::openat(
                dir,
                name,
                OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NOATIME,
                Mode::empty(),
            ) {
                Ok(fd) => return Ok(fd),
                Err(err) => {
                    let io_err: io::Error = err.into();
                    if matches!(
                        io_err.raw_os_error(),
                        Some(code)
                            if code == libc::EPERM
                                || code == libc::EINVAL
                                || code == libc::EOPNOTSUPP
                    ) {
                        tracing::trace!(
                            %io_err,
                            "O_NOATIME openat rejected; retrying without O_NOATIME"
                        );
                        return self.openat_read(dir, name);
                    }
                    return Err(io_err);
                }
            }
        }
        #[cfg(not(target_os = "linux"))]
        let _ = use_noatime;
        self.openat_read(dir, name)
    }
    fn advise_read(&self, fd: BorrowedFd<'_>, hint: EffectiveReadHint, apply_fd_mode: bool) {
        match hint {
            EffectiveReadHint::None => {}
            EffectiveReadHint::Sequential { offset, len } => {
                #[cfg(target_os = "linux")]
                {
                    if apply_fd_mode {
                        linux_posix_fadvise(fd, 0, 0, libc::POSIX_FADV_SEQUENTIAL);
                    }
                    let prefetch = len.min(PREFETCH_MAX_BYTES);
                    if prefetch > 0 {
                        linux_posix_fadvise(fd, offset, prefetch, libc::POSIX_FADV_WILLNEED);
                    }
                }
                #[cfg(target_os = "macos")]
                {
                    if apply_fd_mode && let Err(err) = mac_fcntl(fd, libc::F_RDAHEAD, 1) {
                        tracing::trace!(%err, "F_RDAHEAD sequential hint ignored");
                    }
                    if len >= 65_536 {
                        mac_rdadvise(fd, offset, len.min(PREFETCH_MAX_BYTES));
                    }
                }
            }
            EffectiveReadHint::Random {
                offset,
                prefetch_len,
                ..
            } => {
                #[cfg(target_os = "linux")]
                {
                    if apply_fd_mode {
                        linux_posix_fadvise(fd, 0, 0, libc::POSIX_FADV_RANDOM);
                    }
                    let prefetch = prefetch_len.min(PREFETCH_MAX_BYTES);
                    if prefetch > 0 {
                        linux_posix_fadvise(fd, offset, prefetch, libc::POSIX_FADV_WILLNEED);
                    }
                }
                #[cfg(target_os = "macos")]
                {
                    if apply_fd_mode && let Err(err) = mac_fcntl(fd, libc::F_RDAHEAD, 0) {
                        tracing::trace!(%err, "F_RDAHEAD random hint ignored");
                    }
                    let prefetch = prefetch_len.min(PREFETCH_MAX_BYTES);
                    if prefetch > 0 {
                        mac_rdadvise(fd, offset, prefetch);
                    }
                }
            }
        }
    }
    fn openat_segment_rw(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        create: bool,
        cold_write: bool,
    ) -> io::Result<OwnedFd> {
        let mut flags = OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW;
        if create {
            flags |= OFlags::CREATE | OFlags::EXCL;
        }
        let fd = rustix::fs::openat(dir, name, flags, Mode::RUSR | Mode::WUSR)?;
        #[cfg(target_os = "macos")]
        if cold_write {
            use std::os::fd::AsFd;
            if let Err(error) = mac_fcntl(fd.as_fd(), libc::F_NOCACHE, 1) {
                tracing::trace!(%error, "F_NOCACHE hint ignored");
            }
        }
        #[cfg(target_os = "linux")]
        let _ = cold_write;
        Ok(fd)
    }

    fn sync_file(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        if mode == SyncMode::Relaxed {
            return Ok(());
        }
        #[cfg(target_os = "macos")]
        {
            mac_fcntl(
                fd,
                if mode == SyncMode::Strict {
                    libc::F_FULLFSYNC
                } else {
                    libc::F_BARRIERFSYNC
                },
                0,
            )
        }
        #[cfg(target_os = "linux")]
        {
            rustix::fs::fdatasync(fd).map_err(Into::into)
        }
    }
    fn sync_dir(&self, fd: BorrowedFd<'_>, mode: SyncMode) -> io::Result<()> {
        if mode == SyncMode::Relaxed {
            return Ok(());
        }
        #[cfg(target_os = "macos")]
        {
            mac_fcntl(
                fd,
                if mode == SyncMode::Strict {
                    libc::F_FULLFSYNC
                } else {
                    libc::F_BARRIERFSYNC
                },
                0,
            )
        }
        #[cfg(target_os = "linux")]
        {
            rustix::fs::fsync(fd).map_err(Into::into)
        }
    }
    fn pread(&self, fd: BorrowedFd<'_>, buf: &mut [u8], offset: u64) -> io::Result<usize> {
        rustix::io::pread(fd, buf, offset).map_err(Into::into)
    }
    fn openat_read(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
        rustix::fs::openat(
            dir,
            name,
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::empty(),
        )
        .map_err(Into::into)
    }
    fn openat_create_tmp(
        &self,
        dir: BorrowedFd<'_>,
        name: &str,
        cold_write: bool,
    ) -> io::Result<OwnedFd> {
        use std::os::fd::AsFd;
        let fd = rustix::fs::openat(
            dir,
            name,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::RUSR | Mode::WUSR,
        )?;
        #[cfg(target_os = "macos")]
        if cold_write && let Err(error) = mac_fcntl(fd.as_fd(), libc::F_NOCACHE, 1) {
            tracing::trace!(%error, "F_NOCACHE hint ignored");
        }
        #[cfg(target_os = "linux")]
        let _ = (cold_write, fd.as_fd());
        Ok(fd)
    }
    fn renameat_into_shard(
        &self,
        tmp: BorrowedFd<'_>,
        name: &str,
        shard: BorrowedFd<'_>,
        blob: &str,
    ) -> io::Result<()> {
        rustix::fs::renameat(tmp, name, shard, blob).map_err(Into::into)
    }
    fn unlinkat_file(&self, dir: BorrowedFd<'_>, name: &str) -> io::Result<()> {
        rustix::fs::unlinkat(dir, name, AtFlags::empty()).map_err(Into::into)
    }
    fn post_sync_cold_hint(&self, fd: BorrowedFd<'_>) -> io::Result<()> {
        #[cfg(target_os = "linux")]
        {
            if let Err(error) = rustix::fs::fadvise(fd, 0, None, rustix::fs::Advice::DontNeed) {
                tracing::trace!(%error, "POSIX_FADV_DONTNEED hint ignored");
            }
            Ok(())
        }
        #[cfg(target_os = "macos")]
        {
            let _ = fd;
            Ok(())
        }
    }
    fn copy_file_seam(
        &self,
        src: BorrowedFd<'_>,
        dst: BorrowedFd<'_>,
        len: u64,
    ) -> io::Result<u64> {
        let mut offset = 0_u64;
        #[cfg(target_os = "linux")]
        {
            use std::os::fd::AsRawFd;
            while offset < len {
                let mut src_offset = libc::off_t::try_from(offset)
                    .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
                let count = (len - offset).min(1024 * 1024) as usize;
                // SAFETY: both descriptors are borrowed and src_offset is valid for the call.
                let copied = unsafe {
                    libc::copy_file_range(
                        src.as_raw_fd(),
                        &mut src_offset,
                        dst.as_raw_fd(),
                        std::ptr::null_mut(),
                        count,
                        0,
                    )
                };
                if copied == 0 {
                    return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
                }
                if copied < 0 {
                    let error = io::Error::last_os_error();
                    if error.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    if unsupported(&error) {
                        break;
                    }
                    return Err(error);
                }
                offset += copied as u64;
            }
        }
        let mut buffer = [0_u8; 65_536];
        while offset < len {
            let want = usize::try_from((len - offset).min(buffer.len() as u64))
                .map_err(io::Error::other)?;
            let read = match self.pread(src, &mut buffer[..want], offset) {
                Ok(read) => read,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            };
            if read == 0 {
                return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
            }
            let mut written = 0;
            while written < read {
                let count = match rustix::io::write(dst, &buffer[written..read]) {
                    Ok(count) => count,
                    Err(rustix::io::Errno::INTR) => continue,
                    Err(error) => return Err(error.into()),
                };
                if count == 0 {
                    return Err(io::Error::from(io::ErrorKind::WriteZero));
                }
                written += count;
            }
            offset += read as u64;
        }
        Ok(offset)
    }
}
