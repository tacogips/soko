//! Reusable pure-Rust mock SFTP server (`strumwolf/mock-sftp-server`-inspired)
//! built on `russh` and `russh-sftp` for integration testing and local fixtures.

use std::collections::HashMap;
use std::fs::{self, File as StdFile, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::keys::{HashAlg, PrivateKey, PublicKey};
use russh::server::{Auth, ChannelOpenHandle, Msg, Server as _, Session, VerifiedPublicKey};
use russh::{Channel, ChannelId};
use russh_sftp::protocol::{
    Attrs, Data, File, FileAttributes, Handle, Name, OpenFlags, SftpHandle, SftpString, Status,
    StatusCode, Version,
};
use tokio::net::TcpListener;
use tokio::sync::{Mutex, oneshot};

use crate::AdapterError;

/// Configuration for [`MockSftpServer`].
#[derive(Debug, Clone)]
pub struct MockSftpConfig {
    /// Local directory exposed as `/` by the mock SFTP server.
    pub root: PathBuf,
    /// Username accepted for password and public-key authentication.
    pub username: String,
    /// Optional password accepted for password authentication.
    pub password: Option<String>,
    /// OpenSSH-formatted public keys accepted for public-key authentication.
    pub authorized_public_keys: Vec<String>,
}

/// Running in-process mock SFTP server listening on loopback (`127.0.0.1:<port>`).
///
/// Dropping this handle cleanly aborts the background server task.
#[derive(Debug)]
pub struct MockSftpServer {
    pub addr: SocketAddr,
    pub host_key_fingerprint: String,
    shutdown_tx: Option<oneshot::Sender<()>>,
    task: tokio::task::JoinHandle<()>,
}

impl MockSftpServer {
    /// Starts a new [`MockSftpServer`] bound to an ephemeral `127.0.0.1:0` port.
    pub async fn start(config: MockSftpConfig) -> Result<Self, AdapterError> {
        if config.username.trim().is_empty() {
            return Err(AdapterError::AccessDenied(
                "mock SFTP username must not be empty".to_owned(),
            ));
        }

        let mut authorized_keys = Vec::with_capacity(config.authorized_public_keys.len());
        for raw_key in &config.authorized_public_keys {
            let parsed = PublicKey::from_openssh(raw_key.trim()).map_err(|err| {
                AdapterError::AccessDenied(format!("invalid authorized OpenSSH public key: {err}"))
            })?;
            authorized_keys.push(parsed);
        }

        let mut seed = [0u8; 32];
        getrandom::fill(&mut seed).map_err(|err| {
            AdapterError::Io(format!("failed to generate mock SFTP host key seed: {err}"))
        })?;
        let host_key = PrivateKey::from(Ed25519Keypair::from_seed(&seed));
        let host_key_fingerprint = host_key
            .public_key()
            .fingerprint(HashAlg::Sha256)
            .to_string();

        let ssh_config = Arc::new(russh::server::Config {
            auth_rejection_time: Duration::from_millis(10),
            auth_rejection_time_initial: Some(Duration::from_millis(0)),
            keys: vec![host_key],
            ..Default::default()
        });

        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|err| AdapterError::Io(format!("failed to bind mock SFTP listener: {err}")))?;
        let addr = listener.local_addr().map_err(|err| {
            AdapterError::Io(format!("failed to read mock SFTP listener address: {err}"))
        })?;

        let mut server = MockSshServer {
            state: Arc::new(MockServerState {
                root: config.root,
                username: config.username,
                password: config.password,
                authorized_keys,
            }),
        };

        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
        let task = tokio::spawn(async move {
            tokio::select! {
                _ = server.run_on_socket(ssh_config, &listener) => {}
                _ = shutdown_rx => {}
            }
        });

        Ok(Self {
            addr,
            host_key_fingerprint,
            shutdown_tx: Some(shutdown_tx),
            task,
        })
    }

    #[must_use]
    pub const fn addr(&self) -> SocketAddr {
        self.addr
    }

    #[must_use]
    pub const fn port(&self) -> u16 {
        self.addr.port()
    }

    #[must_use]
    pub fn host_key_fingerprint(&self) -> &str {
        &self.host_key_fingerprint
    }

    /// Explicitly shuts down the background server task.
    pub fn shutdown(mut self) {
        self.stop_inner();
    }

    fn stop_inner(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        self.task.abort();
    }
}

impl Drop for MockSftpServer {
    fn drop(&mut self) {
        self.stop_inner();
    }
}

struct MockServerState {
    root: PathBuf,
    username: String,
    password: Option<String>,
    authorized_keys: Vec<PublicKey>,
}

#[derive(Clone)]
struct MockSshServer {
    state: Arc<MockServerState>,
}

impl russh::server::Server for MockSshServer {
    type Handler = MockSshSession;

    fn new_client(&mut self, _peer_addr: Option<SocketAddr>) -> Self::Handler {
        MockSshSession {
            state: Arc::clone(&self.state),
            channels: Arc::new(Mutex::new(HashMap::new())),
        }
    }
}

struct MockSshSession {
    state: Arc<MockServerState>,
    channels: Arc<Mutex<HashMap<ChannelId, Channel<Msg>>>>,
}

impl russh::server::Handler for MockSshSession {
    type Error = russh::Error;

    async fn auth_password(&mut self, user: &str, password: &str) -> Result<Auth, Self::Error> {
        if user == self.state.username && self.state.password.as_deref() == Some(password) {
            Ok(Auth::Accept)
        } else {
            Ok(Auth::Reject {
                proceed_with_methods: None,
                partial_success: false,
            })
        }
    }

    async fn auth_publickey(
        &mut self,
        user: &str,
        public_key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        if user == self.state.username
            && self
                .state
                .authorized_keys
                .iter()
                .any(|allowed| allowed.key_data() == public_key.public_key.key_data())
        {
            Ok(Auth::Accept)
        } else {
            Ok(Auth::Reject {
                proceed_with_methods: None,
                partial_success: false,
            })
        }
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.channels.lock().await.insert(channel.id(), channel);
        reply.accept().await;
        Ok(())
    }

    async fn channel_eof(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        let _ = session.close(channel);
        Ok(())
    }

    async fn subsystem_request(
        &mut self,
        channel_id: ChannelId,
        name: &str,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        if name == "sftp" {
            let channel = self.channels.lock().await.remove(&channel_id);
            if let Some(ch) = channel {
                session.channel_success(channel_id)?;
                let handler = MockSftpHandler::new(self.state.root.clone());
                tokio::spawn(async move {
                    russh_sftp::server::run(ch.into_stream(), handler).await;
                });
                return Ok(());
            }
        }
        session.channel_failure(channel_id)?;
        Ok(())
    }
}

enum OpenHandle {
    File(StdFile),
    Dir { entries: Vec<File>, read_done: bool },
}

struct MockSftpHandler {
    root: PathBuf,
    next_id: u64,
    handles: HashMap<String, OpenHandle>,
}

impl MockSftpHandler {
    fn new(root: PathBuf) -> Self {
        Self {
            root,
            next_id: 1,
            handles: HashMap::new(),
        }
    }

    fn resolve(&self, remote_path: &str) -> Result<PathBuf, StatusCode> {
        if remote_path.contains('\0') || remote_path.contains('\\') {
            return Err(StatusCode::PermissionDenied);
        }
        let trimmed = remote_path.trim_start_matches('/');
        let mut out = self.root.clone();
        if trimmed.is_empty() {
            return Ok(out);
        }
        for seg in trimmed.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return Err(StatusCode::PermissionDenied);
            }
            out.push(seg);
        }
        Ok(out)
    }

    fn alloc_handle(&mut self, entry: OpenHandle) -> SftpHandle {
        let id = format!("h-{}", self.next_id);
        self.next_id += 1;
        self.handles.insert(id.clone(), entry);
        SftpHandle::from(id)
    }
}

fn ok_status(id: u32) -> Status {
    Status {
        id,
        status_code: StatusCode::Ok,
        error_message: "ok".to_owned(),
        language_tag: "en-US".to_owned(),
    }
}

fn map_io_err(err: &std::io::Error) -> StatusCode {
    match err.kind() {
        std::io::ErrorKind::NotFound => StatusCode::NoSuchFile,
        std::io::ErrorKind::PermissionDenied => StatusCode::PermissionDenied,
        _ => StatusCode::Failure,
    }
}

impl russh_sftp::server::Handler for MockSftpHandler {
    type Error = StatusCode;

    fn unimplemented(&self) -> Self::Error {
        StatusCode::OpUnsupported
    }

    async fn init(
        &mut self,
        _version: u32,
        _extensions: HashMap<String, String>,
    ) -> Result<Version, Self::Error> {
        Ok(Version::new())
    }

    async fn open(
        &mut self,
        id: u32,
        filename: SftpString,
        pflags: OpenFlags,
        _attrs: FileAttributes,
    ) -> Result<Handle, Self::Error> {
        let path = self.resolve(filename.as_str())?;
        let mut opts = OpenOptions::new();
        if pflags.contains(OpenFlags::READ) {
            opts.read(true);
        }
        if pflags.contains(OpenFlags::WRITE) {
            opts.write(true);
        }
        if pflags.contains(OpenFlags::CREATE) {
            opts.create(true);
        }
        if pflags.contains(OpenFlags::TRUNCATE) {
            opts.truncate(true);
        }
        if pflags.contains(OpenFlags::APPEND) {
            opts.append(true);
        }
        let file = opts.open(&path).map_err(|e| map_io_err(&e))?;
        let handle = self.alloc_handle(OpenHandle::File(file));
        Ok(Handle { id, handle })
    }

    async fn close(&mut self, id: u32, handle: SftpHandle) -> Result<Status, Self::Error> {
        let key = String::from_utf8_lossy(handle.as_bytes()).into_owned();
        self.handles.remove(&key);
        Ok(ok_status(id))
    }

    async fn read(
        &mut self,
        id: u32,
        handle: SftpHandle,
        offset: u64,
        len: u32,
    ) -> Result<Data, Self::Error> {
        let key = String::from_utf8_lossy(handle.as_bytes()).into_owned();
        let Some(OpenHandle::File(file)) = self.handles.get_mut(&key) else {
            return Err(StatusCode::Failure);
        };
        file.seek(SeekFrom::Start(offset))
            .map_err(|e| map_io_err(&e))?;
        let buf_len = usize::try_from(len).map_err(|_| StatusCode::Failure)?;
        let mut buf = vec![0u8; buf_len];
        let n = file.read(&mut buf).map_err(|e| map_io_err(&e))?;
        if n == 0 {
            return Err(StatusCode::Eof);
        }
        buf.truncate(n);
        Ok(Data { id, data: buf })
    }

    async fn write(
        &mut self,
        id: u32,
        handle: SftpHandle,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<Status, Self::Error> {
        let key = String::from_utf8_lossy(handle.as_bytes()).into_owned();
        let Some(OpenHandle::File(file)) = self.handles.get_mut(&key) else {
            return Err(StatusCode::Failure);
        };
        file.seek(SeekFrom::Start(offset))
            .map_err(|e| map_io_err(&e))?;
        file.write_all(&data).map_err(|e| map_io_err(&e))?;
        Ok(ok_status(id))
    }

    async fn lstat(&mut self, id: u32, path: SftpString) -> Result<Attrs, Self::Error> {
        let local = self.resolve(path.as_str())?;
        let meta = fs::symlink_metadata(&local).map_err(|e| map_io_err(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&meta),
        })
    }

    async fn stat(&mut self, id: u32, path: SftpString) -> Result<Attrs, Self::Error> {
        let local = self.resolve(path.as_str())?;
        let meta = fs::metadata(&local).map_err(|e| map_io_err(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&meta),
        })
    }

    async fn fstat(&mut self, id: u32, handle: SftpHandle) -> Result<Attrs, Self::Error> {
        let key = String::from_utf8_lossy(handle.as_bytes()).into_owned();
        let Some(OpenHandle::File(file)) = self.handles.get(&key) else {
            return Err(StatusCode::Failure);
        };
        let meta = file.metadata().map_err(|e| map_io_err(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&meta),
        })
    }

    async fn opendir(&mut self, id: u32, path: SftpString) -> Result<Handle, Self::Error> {
        let local = self.resolve(path.as_str())?;
        let rd = fs::read_dir(&local).map_err(|e| map_io_err(&e))?;
        let mut entries = Vec::new();
        for item in rd {
            let entry = item.map_err(|e| map_io_err(&e))?;
            let name = entry.file_name().to_string_lossy().into_owned();
            let meta = fs::symlink_metadata(entry.path()).map_err(|e| map_io_err(&e))?;
            entries.push(File::new(name, FileAttributes::from(&meta)));
        }
        let handle = self.alloc_handle(OpenHandle::Dir {
            entries,
            read_done: false,
        });
        Ok(Handle { id, handle })
    }

    async fn readdir(&mut self, id: u32, handle: SftpHandle) -> Result<Name, Self::Error> {
        let key = String::from_utf8_lossy(handle.as_bytes()).into_owned();
        let Some(OpenHandle::Dir { entries, read_done }) = self.handles.get_mut(&key) else {
            return Err(StatusCode::Failure);
        };
        if *read_done {
            return Err(StatusCode::Eof);
        }
        *read_done = true;
        Ok(Name {
            id,
            files: std::mem::take(entries),
        })
    }

    async fn remove(&mut self, id: u32, filename: SftpString) -> Result<Status, Self::Error> {
        let local = self.resolve(filename.as_str())?;
        fs::remove_file(&local).map_err(|e| map_io_err(&e))?;
        Ok(ok_status(id))
    }

    async fn mkdir(
        &mut self,
        id: u32,
        path: SftpString,
        _attrs: FileAttributes,
    ) -> Result<Status, Self::Error> {
        let local = self.resolve(path.as_str())?;
        fs::create_dir(&local).map_err(|e| map_io_err(&e))?;
        Ok(ok_status(id))
    }

    async fn rmdir(&mut self, id: u32, path: SftpString) -> Result<Status, Self::Error> {
        let local = self.resolve(path.as_str())?;
        fs::remove_dir(&local).map_err(|e| map_io_err(&e))?;
        Ok(ok_status(id))
    }

    async fn realpath(&mut self, id: u32, path: SftpString) -> Result<Name, Self::Error> {
        let raw = path.as_str();
        let normalized = if raw.is_empty() || raw == "." || raw == "/" {
            "/".to_owned()
        } else {
            let mut segs = Vec::new();
            for seg in raw.trim_start_matches('/').split('/') {
                if seg.is_empty() || seg == "." {
                    continue;
                }
                if seg == ".." {
                    return Err(StatusCode::PermissionDenied);
                }
                segs.push(seg);
            }
            if segs.is_empty() {
                "/".to_owned()
            } else {
                format!("/{}", segs.join("/"))
            }
        };
        Ok(Name {
            id,
            files: vec![File::dummy(normalized)],
        })
    }

    async fn rename(
        &mut self,
        id: u32,
        oldpath: SftpString,
        newpath: SftpString,
    ) -> Result<Status, Self::Error> {
        let old_local = self.resolve(oldpath.as_str())?;
        let new_local = self.resolve(newpath.as_str())?;
        fs::rename(&old_local, &new_local).map_err(|e| map_io_err(&e))?;
        Ok(ok_status(id))
    }
}
