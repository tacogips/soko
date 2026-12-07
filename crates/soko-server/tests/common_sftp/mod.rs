//! In-process mock SFTP server for E2E S3-over-SFTP integration tests.

use std::{
    collections::HashMap,
    fs::{self, File as StdFile, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use russh::{
    Channel, ChannelId,
    keys::{HashAlg, PrivateKey, ssh_key::private::Ed25519Keypair},
    server::{Auth, ChannelOpenHandle, Msg, Server as _, Session},
};
use russh_sftp::protocol::{
    Attrs, Data, File, FileAttributes, Handle, Name, OpenFlags, SftpHandle, SftpString, Status,
    StatusCode, Version,
};
use tokio::{net::TcpListener, sync::Mutex};

pub const SFTP_USER: &str = "sftp-tester";
pub const SFTP_PASS: &str = "sftp-s3cret";

#[derive(Clone)]
struct MockSshServer {
    root: PathBuf,
}

impl russh::server::Server for MockSshServer {
    type Handler = MockSshSession;

    fn new_client(&mut self, _peer_addr: Option<SocketAddr>) -> Self::Handler {
        MockSshSession {
            root: self.root.clone(),
            channels: Arc::new(Mutex::new(HashMap::new())),
        }
    }
}

struct MockSshSession {
    root: PathBuf,
    channels: Arc<Mutex<HashMap<ChannelId, Channel<Msg>>>>,
}

impl russh::server::Handler for MockSshSession {
    type Error = russh::Error;

    async fn auth_password(&mut self, user: &str, password: &str) -> Result<Auth, Self::Error> {
        if user == SFTP_USER && password == SFTP_PASS {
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
        if name == "sftp"
            && let Some(ch) = self.channels.lock().await.remove(&channel_id)
        {
            session.channel_success(channel_id)?;
            let handler = MockSftpHandler::new(self.root.clone());
            tokio::spawn(async move {
                russh_sftp::server::run(ch.into_stream(), handler).await;
            });
            return Ok(());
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
        let trimmed = remote_path.trim_start_matches('/');
        let mut out = self.root.clone();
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
        let mut buf = vec![0u8; len as usize];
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

    async fn realpath(&mut self, id: u32, path: SftpString) -> Result<Name, Self::Error> {
        let normalized = if path.is_empty() || path.as_str() == "." {
            "/"
        } else {
            path.as_str()
        };
        Ok(Name {
            id,
            files: vec![File::dummy(normalized)],
        })
    }
}

pub async fn start_mock_sftp_server(root: &Path) -> (u16, String, tokio::task::JoinHandle<()>) {
    let mut seed = [0u8; 32];
    getrandom::fill(&mut seed).expect("fill key seed");
    let host_key = PrivateKey::from(Ed25519Keypair::from_seed(&seed));
    let fingerprint = host_key
        .public_key()
        .fingerprint(HashAlg::Sha256)
        .to_string();

    let config = Arc::new(russh::server::Config {
        auth_rejection_time: Duration::from_millis(10),
        auth_rejection_time_initial: Some(Duration::from_millis(0)),
        keys: vec![host_key],
        ..Default::default()
    });

    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind mock sftp listener");
    let port = listener.local_addr().expect("local addr").port();
    let mut server = MockSshServer {
        root: root.to_path_buf(),
    };
    let task = tokio::spawn(async move {
        let _ = server.run_on_socket(config, &listener).await;
    });
    (port, fingerprint, task)
}
