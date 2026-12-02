//! Three-way DTLS fingerprint verification.

use rd_identity::{cert_sha256, sdp_fingerprint_sha256, verify_dtls_fingerprint, IdentityError};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum DtlsError {
    #[error("signed fingerprint is not a 64-char lowercase hex string")]
    MalformedSignedFingerprint,
    #[error("remote certificate chain is empty")]
    EmptyCertificate,
    #[error("identity: {0}")]
    Identity(#[from] IdentityError),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DtlsVerification {
    pub signed_fingerprint: String,
    pub sdp_fingerprint: String,
    pub certificate_fingerprint: String,
}

/// Verify signed fingerprint == SDP a=fingerprint == leaf certificate SHA-256.
pub fn verify_three_way(
    signed_fingerprint_sha256: &str,
    sdp: &str,
    remote_certificates_der: &[Vec<u8>],
) -> Result<DtlsVerification, DtlsError> {
    if signed_fingerprint_sha256.len() != 64
        || !signed_fingerprint_sha256
            .chars()
            .all(|c| c.is_ascii_hexdigit())
    {
        return Err(DtlsError::MalformedSignedFingerprint);
    }
    let leaf = remote_certificates_der
        .first()
        .ok_or(DtlsError::EmptyCertificate)?;
    let sdp_fp = sdp_fingerprint_sha256(sdp)?;
    let cert_fp = cert_sha256(leaf);
    verify_dtls_fingerprint(signed_fingerprint_sha256, sdp, leaf)?;
    Ok(DtlsVerification {
        signed_fingerprint: signed_fingerprint_sha256.to_ascii_lowercase(),
        sdp_fingerprint: sdp_fp,
        certificate_fingerprint: cert_fp,
    })
}
