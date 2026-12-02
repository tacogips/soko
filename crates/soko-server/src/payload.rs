//! Verification of request body digests before storage publication.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use md5::{Digest, Md5};
use sha2::Sha256;
use soko_s3_core::{
    sigv4::{PayloadHashMode, StreamingSigV4Verifier, VerifiedAuth},
    types::S3Error,
};

fn error(code: &str) -> S3Error {
    S3Error {
        status: if code == "AccessDenied" { 403 } else { 400 },
        code: code.to_owned(),
        message: "request body verification failed".into(),
        resource: None,
        request_id: None,
    }
}

/// Incrementally verifies signed request data while returning decoded bytes for staging.
pub struct PayloadVerifier {
    expected_sha256: Option<String>,
    expected_md5: Option<Vec<u8>>,
    sha256: Sha256,
    md5: Md5,
    streaming: Option<StreamingSigV4Verifier>,
}

impl PayloadVerifier {
    /// Creates a verifier from verified authentication and an optional Content-MD5 header.
    pub fn new(
        auth: &VerifiedAuth,
        secret: &str,
        content_md5: Option<&str>,
        allow_unsigned: bool,
    ) -> Result<Self, S3Error> {
        let expected_md5 = content_md5
            .map(|value| STANDARD.decode(value).map_err(|_| error("InvalidDigest")))
            .transpose()?;
        if expected_md5
            .as_ref()
            .is_some_and(|digest| digest.len() != 16)
        {
            return Err(error("InvalidDigest"));
        }
        let (expected_sha256, streaming) = match &auth.payload_mode {
            PayloadHashMode::ExactSha256(value) => (Some(value.to_ascii_lowercase()), None),
            PayloadHashMode::UnsignedPayload if allow_unsigned => (None, None),
            PayloadHashMode::UnsignedPayload => return Err(error("AccessDenied")),
            PayloadHashMode::StreamingAws4HmacSha256 { content_len } => (
                None,
                Some(StreamingSigV4Verifier::new(
                    secret,
                    &auth.signing_date,
                    &auth.region,
                    &auth.seed_signature,
                    *content_len,
                )),
            ),
        };
        Ok(Self {
            expected_sha256,
            expected_md5,
            sha256: Sha256::new(),
            md5: Md5::new(),
            streaming,
        })
    }

    /// Verifies a wire chunk and returns decoded bytes suitable for temporary staging.
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<u8>, S3Error> {
        let decoded = if let Some(verifier) = &mut self.streaming {
            verifier.feed(bytes)?
        } else {
            bytes.to_vec()
        };
        self.sha256.update(&decoded);
        self.md5.update(&decoded);
        Ok(decoded)
    }

    /// Completes verification. Staged data must be published only after this succeeds.
    pub fn finish(self) -> Result<(), S3Error> {
        if let Some(streaming) = self.streaming {
            streaming.finish()?;
        }
        if self
            .expected_sha256
            .is_some_and(|expected| expected != hex::encode(self.sha256.finalize()))
        {
            return Err(error("XAmzContentSHA256Mismatch"));
        }
        if self
            .expected_md5
            .is_some_and(|expected| expected.as_slice() != self.md5.finalize().as_slice())
        {
            return Err(error("BadDigest"));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn auth(payload_mode: PayloadHashMode) -> VerifiedAuth {
        VerifiedAuth {
            access_key_id: "example".into(),
            payload_mode,
            is_presigned: false,
            seed_signature: String::new(),
            signing_date: String::new(),
            region: String::new(),
        }
    }

    #[test]
    fn checks_sha_and_content_md5() {
        let sha = hex::encode(Sha256::digest(b"body"));
        let md5 = STANDARD.encode(Md5::digest(b"body"));
        let mut verifier = PayloadVerifier::new(
            &auth(PayloadHashMode::ExactSha256(sha)),
            "",
            Some(&md5),
            false,
        )
        .expect("verifier");
        assert_eq!(verifier.feed(b"bo").expect("first"), b"bo");
        assert_eq!(verifier.feed(b"dy").expect("second"), b"dy");
        assert!(verifier.finish().is_ok());
        let mut bad = PayloadVerifier::new(
            &auth(PayloadHashMode::ExactSha256("00".repeat(32))),
            "",
            None,
            false,
        )
        .expect("verifier");
        bad.feed(b"body").expect("feed");
        assert_eq!(
            bad.finish().expect_err("mismatch").code,
            "XAmzContentSHA256Mismatch"
        );
    }

    #[test]
    fn unsigned_and_bad_md5_are_rejected() {
        assert!(
            PayloadVerifier::new(&auth(PayloadHashMode::UnsignedPayload), "", None, false).is_err()
        );
        let mut verifier = PayloadVerifier::new(
            &auth(PayloadHashMode::UnsignedPayload),
            "",
            Some("AAAAAAAAAAAAAAAAAAAAAA=="),
            true,
        )
        .expect("verifier");
        verifier.feed(b"body").expect("feed");
        assert_eq!(verifier.finish().expect_err("mismatch").code, "BadDigest");
    }
}
