//! Multipart operations with ownership and body verification.

use crate::{
    derivatives::DerivativeHandle,
    payload::PayloadVerifier,
    response::ResponseBody,
    server::{empty, s3_error, storage_error, xml},
};
use bytes::{Buf, Bytes};
use http::{Request, Response, StatusCode, header};
use http_body_util::BodyExt;
use hyper::body::Incoming;
use soko_s3_core::{
    sigv4::VerifiedAuth,
    types::S3Error,
    xml::{
        CompleteMultipartResult, CreateMultipartResult, encode_complete_multipart_result_xml,
        encode_create_multipart_xml, parse_complete_multipart_request_xml,
    },
};
use soko_storage::{MultipartPartInput, StorageEngine};
use std::{
    io::{self, Read},
    sync::Arc,
};
use tokio::sync::mpsc;

enum UploadChunk {
    Data(Bytes),
    VerifiedEnd,
    Failed,
}

struct ChannelReader {
    rx: mpsc::Receiver<UploadChunk>,
    current: Bytes,
}
impl Read for ChannelReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if output.is_empty() {
            return Ok(0);
        }
        while self.current.is_empty() {
            match self.rx.blocking_recv() {
                Some(UploadChunk::Data(bytes)) => self.current = bytes,
                Some(UploadChunk::VerifiedEnd) => return Ok(0),
                Some(UploadChunk::Failed) | None => {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "upload was not verified",
                    ));
                }
            }
        }
        let count = output.len().min(self.current.len());
        output[..count].copy_from_slice(&self.current[..count]);
        self.current.advance(count);
        Ok(count)
    }
}

fn verifier(
    request: &Request<Incoming>,
    auth: &VerifiedAuth,
    secret: &str,
    allow_unsigned: bool,
) -> Result<PayloadVerifier, S3Error> {
    let md5 = request
        .headers()
        .get("content-md5")
        .map(|v| v.to_str().map_err(|_| s3_error(400, "InvalidDigest")))
        .transpose()?;
    PayloadVerifier::new(auth, secret, md5, allow_unsigned)
}

/// Verifies bounded XML payloads before parsing them.
pub async fn verified_xml(
    mut request: Request<Incoming>,
    auth: &VerifiedAuth,
    secret: &str,
    allow_unsigned: bool,
) -> Result<Vec<u8>, S3Error> {
    const MAX_XML_BODY: usize = 4 * 1024 * 1024;
    if matches!(auth.payload_mode, soko_s3_core::sigv4::PayloadHashMode::StreamingAws4HmacSha256 { content_len } if content_len > MAX_XML_BODY as u64)
    {
        return Err(s3_error(400, "MalformedXML"));
    }
    let mut verifier = verifier(&request, auth, secret, allow_unsigned)?;
    let mut result = Vec::new();
    while let Some(frame) = request.body_mut().frame().await {
        let frame = frame.map_err(|_| s3_error(400, "IncompleteBody"))?;
        if let Ok(data) = frame.into_data() {
            let decoded = verifier.feed(&data)?;
            if result
                .len()
                .checked_add(decoded.len())
                .is_none_or(|len| len > MAX_XML_BODY)
            {
                return Err(s3_error(400, "MalformedXML"));
            }
            result.extend_from_slice(&decoded);
        }
    }
    verifier.finish()?;
    Ok(result)
}

pub async fn create(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    request: &Request<Incoming>,
) -> Result<Response<ResponseBody>, S3Error> {
    let content_type = request
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("application/octet-stream")
        .to_owned();
    let mut metadata = std::collections::BTreeMap::new();
    for (name, value) in request.headers() {
        if let Some(key) = name.as_str().strip_prefix("x-amz-meta-") {
            metadata.insert(
                key.to_owned(),
                value
                    .to_str()
                    .map_err(|_| s3_error(400, "InvalidRequest"))?
                    .to_owned(),
            );
        }
    }
    let b = bucket.clone();
    let k = key.clone();
    let id = tokio::task::spawn_blocking(move || {
        engine.create_multipart_upload(&b, &k, content_type, metadata)
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
    .map_err(storage_error)?;
    let body = encode_create_multipart_xml(&CreateMultipartResult {
        bucket,
        key,
        upload_id: id,
    })
    .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(xml(body))
}

pub async fn abort(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    id: String,
) -> Result<Response<ResponseBody>, S3Error> {
    tokio::task::spawn_blocking(move || engine.abort_multipart_upload(&bucket, &key, &id))
        .await
        .map_err(|_| s3_error(500, "InternalError"))?
        .map_err(storage_error)?;
    Ok(empty(StatusCode::NO_CONTENT))
}

pub(crate) struct BodyAuth {
    pub auth: VerifiedAuth,
    pub secret: String,
    pub allow_unsigned: bool,
}

pub(crate) async fn complete(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    id: String,
    request: Request<Incoming>,
    body_auth: BodyAuth,
    derivatives: Option<DerivativeHandle>,
) -> Result<Response<ResponseBody>, S3Error> {
    let bytes = verified_xml(
        request,
        &body_auth.auth,
        &body_auth.secret,
        body_auth.allow_unsigned,
    )
    .await?;
    let text = std::str::from_utf8(&bytes).map_err(|_| s3_error(400, "MalformedXML"))?;
    let parts = parse_complete_multipart_request_xml(text)
        .map_err(|_| s3_error(400, "MalformedXML"))?
        .into_iter()
        .map(|part| MultipartPartInput {
            part_number: part.part_number,
            etag: part.etag,
        })
        .collect::<Vec<_>>();
    let permit = engine
        .write_maintenance_pool()
        .acquire_batch(2, engine.fd_wait_timeout())
        .await
        .map_err(storage_error)?;
    let b = bucket.clone();
    let k = key.clone();
    let meta = tokio::task::spawn_blocking(move || {
        engine.complete_multipart_upload_with_permit(&b, &k, &id, &parts, Some(permit))
    })
    .await
    .map_err(|_| s3_error(500, "InternalError"))?
    .map_err(storage_error)?;
    if let Some(handle) = derivatives {
        handle.enqueue_if_eligible(
            bucket.clone(),
            key.clone(),
            meta.generation,
            meta.content_type.clone(),
        );
    }
    let body = encode_complete_multipart_result_xml(&CompleteMultipartResult {
        location: format!("/{bucket}/{key}"),
        bucket,
        key,
        etag: meta.etag,
    })
    .map_err(|_| s3_error(500, "InternalError"))?;
    Ok(xml(body))
}

pub(crate) async fn upload(
    engine: Arc<StorageEngine>,
    bucket: String,
    key: String,
    id: String,
    number: u16,
    mut request: Request<Incoming>,
    body_auth: BodyAuth,
) -> Result<Response<ResponseBody>, S3Error> {
    let mut verifier = verifier(
        &request,
        &body_auth.auth,
        &body_auth.secret,
        body_auth.allow_unsigned,
    )?;
    let permit = engine
        .write_maintenance_pool()
        .acquire_batch(1, engine.fd_wait_timeout())
        .await
        .map_err(storage_error)?;
    let (tx, rx) = mpsc::channel(2);
    let handle = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        engine.upload_part_reader(
            &bucket,
            &key,
            &id,
            number,
            &mut ChannelReader {
                rx,
                current: Bytes::new(),
            },
        )
    });
    let mut verification_error = None;
    let mut receiver_closed = false;
    while let Some(frame) = request.body_mut().frame().await {
        let decoded = match frame {
            Ok(frame) => match frame.into_data() {
                Ok(data) => verifier.feed(&data),
                Err(_) => continue,
            },
            Err(_) => Err(s3_error(400, "IncompleteBody")),
        };
        match decoded {
            Ok(data) => {
                if !data.is_empty() && tx.send(UploadChunk::Data(data.into())).await.is_err() {
                    receiver_closed = true;
                    break;
                }
            }
            Err(error) => {
                verification_error = Some(error);
                break;
            }
        }
    }
    if verification_error.is_none() && !receiver_closed {
        verification_error = verifier.finish().err();
    }
    let terminal = if verification_error.is_some() || receiver_closed {
        UploadChunk::Failed
    } else {
        UploadChunk::VerifiedEnd
    };
    let _ = tx.send(terminal).await;
    drop(tx);
    let result = handle.await.map_err(|_| s3_error(500, "InternalError"))?;
    if let Some(error) = verification_error {
        return Err(error);
    }
    let part = result.map_err(storage_error)?;
    if receiver_closed {
        return Err(s3_error(500, "InternalError"));
    }
    let mut response = empty(StatusCode::OK);
    response.headers_mut().insert(
        header::ETAG,
        http::HeaderValue::from_str(&part.etag).map_err(|_| s3_error(500, "InternalError"))?,
    );
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn channel_close_without_verified_end_fails() {
        let (tx, rx) = mpsc::channel(1);
        drop(tx);
        let mut reader = ChannelReader {
            rx,
            current: Bytes::new(),
        };
        let mut buffer = [0; 8];
        assert_eq!(
            reader.read(&mut buffer).expect_err("unverified EOF").kind(),
            io::ErrorKind::UnexpectedEof
        );
    }

    #[test]
    fn verified_end_completes_after_data() {
        let (tx, rx) = mpsc::channel(2);
        tx.blocking_send(UploadChunk::Data(Bytes::from_static(b"abc")))
            .expect("data");
        tx.blocking_send(UploadChunk::VerifiedEnd).expect("end");
        let mut reader = ChannelReader {
            rx,
            current: Bytes::new(),
        };
        let mut output = Vec::new();
        reader.read_to_end(&mut output).expect("read");
        assert_eq!(output, b"abc");
    }
}
