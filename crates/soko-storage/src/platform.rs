use std::{
    io,
    os::fd::{BorrowedFd, OwnedFd},
};

use crate::config::SyncMode;
use rustix::fs::{AtFlags, Mode, OFlags};

pub trait PlatformIo: Send + Sync {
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

impl PlatformIo for NativePlatformIo {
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
        if cold_write {
            mac_fcntl(fd.as_fd(), libc::F_NOCACHE, 1)?;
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
            rustix::fs::fadvise(fd, 0, None, rustix::fs::Advice::DontNeed).map_err(Into::into)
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
        let mut buffer = [0_u8; 65_536];
        while offset < len {
            let want = usize::try_from((len - offset).min(buffer.len() as u64))
                .map_err(io::Error::other)?;
            let read = self.pread(src, &mut buffer[..want], offset)?;
            if read == 0 {
                return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
            }
            let mut written = 0;
            while written < read {
                let count = rustix::io::write(dst, &buffer[written..read])?;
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
