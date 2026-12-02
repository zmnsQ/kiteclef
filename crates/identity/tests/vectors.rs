use std::collections::HashMap;

use rd_identity::*;
use serde_json::Value;
use uuid::Uuid;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../protocol/v1/vectors.json")).expect("parse vectors")
}

fn key_map(v: &Value) -> HashMap<Uuid, String> {
    v["device_keys"]
        .as_object()
        .expect("device_keys")
        .iter()
        .map(|(k, val)| {
            (
                Uuid::parse_str(k).expect("uuid"),
                val.as_str().expect("key").to_string(),
            )
        })
        .collect()
}

#[test]
fn register_proof_verifies() {
    let v = vectors();
    let challenge = &v["register"]["challenge"];
    let public_key = v["register"]["request"]["public_key"].as_str().unwrap();
    let proof = v["register"]["request"]["proof"].as_str().unwrap();
    verify_device_proof(public_key, challenge, proof).expect("register proof");
}

#[test]
fn all_signaling_frames_verify_and_hashes_match() {
    let v = vectors();
    let keys = key_map(&v);
    let frames = v["signaling"].as_array().expect("signaling");
    let expected = v["frame_hashes"].as_array().expect("frame_hashes");
    assert_eq!(frames.len(), expected.len());
    for (i, frame) in frames.iter().enumerate() {
        let from = Uuid::parse_str(frame["from"].as_str().unwrap()).unwrap();
        let key = keys.get(&from).expect("sender key");
        let hash = verify_frame(frame, key).expect("frame signature");
        assert_eq!(hash, expected[i].as_str().unwrap(), "frame {i} hash");
    }
}

#[test]
fn dtls_fingerprints_match_certificates() {
    let v = vectors();
    let keys = key_map(&v);
    let certs = v["dtls_cert_der"].as_object().expect("certs");
    let frames = v["signaling"].as_array().expect("signaling");
    for frame in frames {
        if frame["type"] != "rtc.offer" && frame["type"] != "rtc.answer" {
            continue;
        }
        let from = frame["from"].as_str().unwrap();
        let cert_b64 = certs.get(from).expect("cert for sender").as_str().unwrap();
        let cert = decode_b64url(cert_b64).expect("cert b64url");
        let signed = frame["payload"]["fingerprint_sha256"].as_str().unwrap();
        let sdp = frame["payload"]["sdp"].as_str().unwrap();
        assert_eq!(cert_sha256(&cert), signed);
        verify_dtls_fingerprint(signed, sdp, &cert).expect("three-way fingerprint");
        assert_eq!(sdp_fingerprint_sha256(sdp).unwrap(), signed);
        let _ = &keys;
    }
}

#[test]
fn generated_key_sign_verify_roundtrip() {
    let key = DeviceKeypair::generate();
    let mut frame = serde_json::json!({
        "v": 1,
        "type": "session.invite",
        "id": Uuid::new_v4(),
        "from": Uuid::new_v4(),
        "to": Uuid::new_v4(),
        "sid": Uuid::new_v4(),
        "generation": 1,
        "key_version": 1,
        "payload": {"mode": "builtin.rtc"}
    });
    key.sign_frame(&mut frame).expect("sign");
    let hash = verify_frame(&frame, &key.public_key_b64()).expect("verify");
    assert_eq!(hash, frame_hash(&frame).unwrap());
    frame["payload"]["mode"] = serde_json::json!("bridge.gamestream");
    assert!(verify_frame(&frame, &key.public_key_b64()).is_err());
}

#[test]
fn pinned_store_rejects_key_conflict_and_version_mismatch() {
    let key = DeviceKeypair::generate();
    let id = Uuid::new_v4();
    let store = PinnedPeerStore::new();
    store
        .pin(PinnedPeer {
            device_id: id,
            key_version: 1,
            public_key_b64: key.public_key_b64(),
        })
        .expect("pin");
    let mut frame = serde_json::json!({
        "v": 1,
        "type": "session.invite",
        "id": Uuid::new_v4(),
        "from": id,
        "to": Uuid::new_v4(),
        "sid": Uuid::new_v4(),
        "generation": 1,
        "key_version": 1,
        "payload": {}
    });
    key.sign_frame(&mut frame).unwrap();
    verify_frame_with_store(&frame, &store).expect("pinned verify");
    frame["key_version"] = serde_json::json!(2);
    key.sign_frame(&mut frame).unwrap();
    assert!(verify_frame_with_store(&frame, &store).is_err());
    let other = DeviceKeypair::generate();
    assert!(store
        .pin(PinnedPeer {
            device_id: id,
            key_version: 1,
            public_key_b64: other.public_key_b64(),
        })
        .is_err());
}

#[test]
fn fingerprint_covers_every_active_media_transport() {
    let fingerprint = ["12"; 32].join(":");
    let other = ["34"; 32].join(":");
    let section = |mid: &str, digest: &str| {
        format!(
            "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:{mid}\r\na=fingerprint:sha-256 {digest}\r\n"
        )
    };
    let first = format!(
        "v=0\r\na=group:BUNDLE a b\r\n{}",
        section("a", &fingerprint)
    );
    assert!(sdp_fingerprint_sha256(&(first.clone() + &section("b", &fingerprint))).is_ok());
    assert!(sdp_fingerprint_sha256(&(first.clone() + &section("b", &other))).is_err());
    assert!(sdp_fingerprint_sha256(
        &(first.clone() + "m=video 9 UDP/TLS/RTP/SAVPF 102\r\na=mid:b\r\n")
    )
    .is_err());
    assert!(sdp_fingerprint_sha256(&(first + &section("outside-bundle", &fingerprint))).is_err());
}
