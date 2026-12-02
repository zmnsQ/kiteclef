//! Device identity, RFC 8785 JCS, Ed25519 signatures and pinned peer trust.
//!
//! The wire contract lives in protocol/v1. This crate deliberately exposes only
//! the primitives that the session and transport crates need.

use std::collections::HashMap;
use std::sync::RwLock;

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine as _;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use thiserror::Error;
use uuid::Uuid;

pub const DEVICE_DOMAIN: &[u8] = b"remoteDesktop/v1/device";
pub const SIGNAL_DOMAIN: &[u8] = b"remoteDesktop/v1/signal";

#[derive(Debug, Error)]
pub enum IdentityError {
    #[error("invalid base64: {0}")]
    Base64(String),
    #[error("invalid key length: expected {expected}, got {actual}")]
    KeyLength { expected: usize, actual: usize },
    #[error("invalid signature length: expected 64, got {0}")]
    SignatureLength(usize),
    #[error("invalid public key: {0}")]
    PublicKey(String),
    #[error("signature verification failed")]
    BadSignature,
    #[error("JCS serialization failed: {0}")]
    Jcs(String),
    #[error("missing field: {0}")]
    MissingField(&'static str),
    #[error("invalid UUID: {0}")]
    Uuid(String),
    #[error("pinned peer not found: {0}")]
    UnknownPeer(Uuid),
    #[error("pinned peer key version mismatch: pinned {pinned}, frame {frame}")]
    KeyVersionMismatch { pinned: u32, frame: u32 },
    #[error("pinned peer key conflict for {0}")]
    PinConflict(Uuid),
    #[error("SDP fingerprint not found")]
    MissingFingerprint,
    #[error("SDP fingerprint malformed")]
    MalformedFingerprint,
}

pub type Result<T> = std::result::Result<T, IdentityError>;

/// A long-lived Ed25519 device key.
#[derive(Clone)]
pub struct DeviceKeypair {
    signing: SigningKey,
}

impl DeviceKeypair {
    pub fn generate() -> Self {
        Self {
            signing: SigningKey::generate(&mut OsRng),
        }
    }

    pub fn from_seed(seed: [u8; 32]) -> Self {
        Self {
            signing: SigningKey::from_bytes(&seed),
        }
    }

    pub fn verifying_key(&self) -> VerifyingKey {
        self.signing.verifying_key()
    }

    pub fn public_key_b64(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.verifying_key().to_bytes())
    }

    pub fn sign_bytes(&self, message: &[u8]) -> Signature {
        self.signing.sign(message)
    }

    /// Sign a device proof: domain + NUL + JCS({"challenge": ..., "public_key": ...}).
    pub fn sign_device_proof(&self, challenge: &Value, public_key_b64: &str) -> Result<String> {
        let body = serde_json::json!({
            "challenge": challenge,
            "public_key": public_key_b64,
        });
        let input = domain_input(DEVICE_DOMAIN, &body)?;
        Ok(URL_SAFE_NO_PAD.encode(self.sign_bytes(&input).to_bytes()))
    }

    /// Sign an endpoint frame. The frame must contain all fields except sig.
    /// The signature is inserted into the frame as a base64url string.
    pub fn sign_frame(&self, frame: &mut Value) -> Result<String> {
        frame
            .as_object_mut()
            .ok_or(IdentityError::MissingField("frame"))?
            .remove("sig");
        let input = domain_input(SIGNAL_DOMAIN, frame)?;
        let sig = URL_SAFE_NO_PAD.encode(self.sign_bytes(&input).to_bytes());
        frame
            .as_object_mut()
            .ok_or(IdentityError::MissingField("frame"))?
            .insert("sig".to_string(), Value::String(sig.clone()));
        Ok(sig)
    }
}

/// JCS-canonicalize a value.
pub fn jcs(value: &Value) -> Result<Vec<u8>> {
    serde_jcs::to_vec(value).map_err(|e| IdentityError::Jcs(e.to_string()))
}

/// domain + zero byte + JCS(value)
pub fn domain_input(domain: &[u8], value: &Value) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity(domain.len() + 1 + 256);
    out.extend_from_slice(domain);
    out.push(0);
    out.extend_from_slice(&jcs(value)?);
    Ok(out)
}

/// SHA-256 of the canonical full frame (including sig), lowercase hex.
pub fn frame_hash(frame: &Value) -> Result<String> {
    Ok(hex_lower(&Sha256::digest(jcs(frame)?)))
}

/// SHA-256 of arbitrary bytes, lowercase hex.
pub fn sha256_hex(bytes: &[u8]) -> String {
    hex_lower(&Sha256::digest(bytes))
}

pub fn hex_lower(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        write!(&mut s, "{b:02x}").expect("hex write");
    }
    s
}

pub fn decode_b64url(s: &str) -> Result<Vec<u8>> {
    URL_SAFE_NO_PAD
        .decode(s)
        .map_err(|e| IdentityError::Base64(e.to_string()))
}

pub fn decode_standard_b64(s: &str) -> Result<Vec<u8>> {
    STANDARD
        .decode(s)
        .map_err(|e| IdentityError::Base64(e.to_string()))
}

pub fn verifying_key_from_b64(s: &str) -> Result<VerifyingKey> {
    let bytes = decode_b64url(s)?;
    let arr: [u8; 32] = bytes
        .try_into()
        .map_err(|v: Vec<u8>| IdentityError::KeyLength {
            expected: 32,
            actual: v.len(),
        })?;
    VerifyingKey::from_bytes(&arr).map_err(|e| IdentityError::PublicKey(e.to_string()))
}

pub fn verify_bytes(public_key_b64: &str, message: &[u8], signature_b64: &str) -> Result<()> {
    let key = verifying_key_from_b64(public_key_b64)?;
    let sig_bytes = decode_b64url(signature_b64)?;
    if sig_bytes.len() != 64 {
        return Err(IdentityError::SignatureLength(sig_bytes.len()));
    }
    let sig = Signature::from_slice(&sig_bytes).map_err(|_| IdentityError::BadSignature)?;
    key.verify(message, &sig)
        .map_err(|_| IdentityError::BadSignature)
}

/// Verify a device proof over {"challenge": challenge, "public_key": public_key}.
pub fn verify_device_proof(public_key_b64: &str, challenge: &Value, proof_b64: &str) -> Result<()> {
    let body = serde_json::json!({
        "challenge": challenge,
        "public_key": public_key_b64,
    });
    let input = domain_input(DEVICE_DOMAIN, &body)?;
    verify_bytes(public_key_b64, &input, proof_b64)
}

/// Verify a signed endpoint frame against an explicit public key.
/// Returns the canonical frame hash on success.
pub fn verify_frame(frame: &Value, public_key_b64: &str) -> Result<String> {
    let sig = frame
        .get("sig")
        .and_then(Value::as_str)
        .ok_or(IdentityError::MissingField("sig"))?;
    let mut unsigned = frame.clone();
    unsigned
        .as_object_mut()
        .ok_or(IdentityError::MissingField("frame"))?
        .remove("sig");
    let input = domain_input(SIGNAL_DOMAIN, &unsigned)?;
    verify_bytes(public_key_b64, &input, sig)?;
    frame_hash(frame)
}

/// Verify a signed endpoint frame against the pinned peer store.
pub fn verify_frame_with_store(frame: &Value, store: &PinnedPeerStore) -> Result<PinnedPeer> {
    let from = frame
        .get("from")
        .and_then(Value::as_str)
        .ok_or(IdentityError::MissingField("from"))?;
    let device_id = Uuid::parse_str(from).map_err(|e| IdentityError::Uuid(e.to_string()))?;
    let key_version = frame
        .get("key_version")
        .and_then(Value::as_u64)
        .ok_or(IdentityError::MissingField("key_version"))? as u32;
    let peer = store
        .get(device_id)
        .ok_or(IdentityError::UnknownPeer(device_id))?;
    if peer.key_version != key_version {
        return Err(IdentityError::KeyVersionMismatch {
            pinned: peer.key_version,
            frame: key_version,
        });
    }
    verify_frame(frame, &peer.public_key_b64)?;
    Ok(peer)
}

/// Extract the normalized sha-256 value from an SDP a=fingerprint line.
pub fn sdp_fingerprint_sha256(sdp: &str) -> Result<String> {
    let mut common = None::<String>;
    let mut session_fp = false;
    let mut media: Vec<(bool, bool, Option<&str>)> = Vec::new();
    let mut group: std::collections::HashSet<&str> = Default::default();
    for line in sdp.lines().map(str::trim) {
        if let Some(m) = line.strip_prefix("m=") {
            let mut fields = m.split_whitespace();
            fields.next();
            let port = fields.next().ok_or(IdentityError::MalformedFingerprint)?;
            let proto = fields.next().ok_or(IdentityError::MalformedFingerprint)?;
            if port != "0" && !proto.contains("TLS") {
                return Err(IdentityError::MalformedFingerprint);
            }
            media.push((port != "0", false, None));
        } else if let Some(mids) = line.strip_prefix("a=group:BUNDLE ") {
            group.extend(mids.split_whitespace());
        } else if let Some(mid) = line.strip_prefix("a=mid:") {
            if let Some(m) = media.last_mut() {
                m.2 = Some(mid);
            }
        } else if let Some(raw) = line.strip_prefix("a=fingerprint:") {
            let (algo, value) = raw
                .split_once(' ')
                .ok_or(IdentityError::MalformedFingerprint)?;
            let octets: Vec<_> = value.split(':').collect();
            if !algo.eq_ignore_ascii_case("sha-256")
                || octets.len() != 32
                || octets
                    .iter()
                    .any(|s| s.len() != 2 || !s.bytes().all(|b| b.is_ascii_hexdigit()))
            {
                return Err(IdentityError::MalformedFingerprint);
            }
            let value = octets.concat().to_ascii_lowercase();
            if common.as_ref().is_some_and(|v| v != &value) {
                return Err(IdentityError::MalformedFingerprint);
            }
            common = Some(value);
            if let Some(m) = media.last_mut() {
                m.1 = true
            } else {
                session_fp = true
            }
        }
    }
    let mut active = std::collections::HashSet::new();
    for (_, has_fp, mid) in media.iter().filter(|m| m.0) {
        let mid = mid.ok_or(IdentityError::MalformedFingerprint)?;
        if (!session_fp && !has_fp) || !group.contains(mid) || !active.insert(mid) {
            return Err(IdentityError::MalformedFingerprint);
        }
    }
    if active.is_empty() {
        return Err(IdentityError::MissingFingerprint);
    }
    common.ok_or(IdentityError::MissingFingerprint)
}

/// SHA-256 of a DER certificate, lowercase hex.
pub fn cert_sha256(cert_der: &[u8]) -> String {
    sha256_hex(cert_der)
}

/// Three-way check: signed fingerprint == SDP fingerprint == actual DTLS cert digest.
pub fn verify_dtls_fingerprint(
    signed_fingerprint_sha256: &str,
    sdp: &str,
    remote_cert_der: &[u8],
) -> Result<()> {
    let sdp_fp = sdp_fingerprint_sha256(sdp)?;
    let cert_fp = cert_sha256(remote_cert_der);
    if signed_fingerprint_sha256.eq_ignore_ascii_case(&sdp_fp)
        && sdp_fp.eq_ignore_ascii_case(&cert_fp)
    {
        Ok(())
    } else {
        Err(IdentityError::BadSignature)
    }
}

/// A pinned peer record.
#[derive(Debug, Clone)]
pub struct PinnedPeer {
    pub device_id: Uuid,
    pub key_version: u32,
    pub public_key_b64: String,
}

/// Thread-safe pinned peer store.
#[derive(Default)]
pub struct PinnedPeerStore {
    peers: RwLock<HashMap<Uuid, PinnedPeer>>,
}

impl PinnedPeerStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn pin(&self, peer: PinnedPeer) -> Result<()> {
        let mut guard = self.peers.write().expect("pinned peer lock");
        if let Some(existing) = guard.get(&peer.device_id) {
            if existing.public_key_b64 != peer.public_key_b64
                || existing.key_version != peer.key_version
            {
                return Err(IdentityError::PinConflict(peer.device_id));
            }
        }
        guard.insert(peer.device_id, peer);
        Ok(())
    }

    pub fn pin_or_replace(&self, peer: PinnedPeer) {
        self.peers
            .write()
            .expect("pinned peer lock")
            .insert(peer.device_id, peer);
    }

    pub fn get(&self, device_id: Uuid) -> Option<PinnedPeer> {
        self.peers
            .read()
            .expect("pinned peer lock")
            .get(&device_id)
            .cloned()
    }

    pub fn remove(&self, device_id: Uuid) -> Option<PinnedPeer> {
        self.peers
            .write()
            .expect("pinned peer lock")
            .remove(&device_id)
    }
}

/// Convenience DTO for a device key as it appears in vectors.json.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceKeyRecord {
    pub device_id: Uuid,
    pub public_key: String,
}
