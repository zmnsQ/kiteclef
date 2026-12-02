use rd_transfer::*;
use uuid::Uuid;

fn u(s: &str) -> Uuid {
    Uuid::parse_str(s).unwrap()
}

#[test]
fn file_chunk_matches_vectors_wire_hex() {
    let sid = u("00000000-0000-4000-8000-000000000003");
    let file_id = u("00000000-0000-4000-8000-000000000014");
    let encoded = encode_file_chunk(sid, 1, file_id, 0, b"abc").unwrap();
    let expected = "010000000000004000800000000000000300000001000000000000400080000000000000140000000000000000616263";
    assert_eq!(hex::encode(&encoded), expected);
    let (header, payload) = decode_file_chunk(&encoded).unwrap();
    assert_eq!(header.version, 1);
    assert_eq!(header.sid, sid);
    assert_eq!(header.generation, 1);
    assert_eq!(header.file_id, file_id);
    assert_eq!(header.offset, 0);
    assert_eq!(payload, b"abc");
}

#[test]
fn receiver_commits_atomically_and_verifies_sha() {
    let dir = tempfile::tempdir().unwrap();
    let content = b"abcdef";
    let offer = FileOffer {
        file_id: u("00000000-0000-4000-8000-000000000014"),
        name: "hello.txt".into(),
        size: content.len() as u64,
        sha256: sha256_bytes(content),
    };
    let mut receiver = FileReceiver::new(offer.clone(), dir.path()).unwrap();
    assert_eq!(receiver.accept().next_offset, 0);
    let h1 = FileChunkHeader {
        version: 1,
        sid: u("00000000-0000-4000-8000-000000000003"),
        generation: 1,
        file_id: offer.file_id,
        offset: 0,
    };
    receiver.write_chunk(h1, b"abc").unwrap();
    let h2 = FileChunkHeader { offset: 3, ..h1 };
    receiver.write_chunk(h2, b"def").unwrap();
    let result = receiver.commit().unwrap();
    assert_eq!(result.status, FileStatus::Complete);
    assert_eq!(
        std::fs::read(dir.path().join("hello.txt")).unwrap(),
        content
    );
}

#[test]
fn receiver_resumes_from_existing_partial() {
    let dir = tempfile::tempdir().unwrap();
    let content = b"abcdef";
    let file_id = u("00000000-0000-4000-8000-000000000014");
    let part = dir.path().join(format!(".{file_id}.part"));
    std::fs::write(&part, b"abc").unwrap();
    let offer = FileOffer {
        file_id,
        name: "resume.bin".into(),
        size: content.len() as u64,
        sha256: sha256_bytes(content),
    };
    let mut receiver = FileReceiver::new(offer.clone(), dir.path()).unwrap();
    assert_eq!(receiver.accept().next_offset, 3);
    let h = FileChunkHeader {
        version: 1,
        sid: u("00000000-0000-4000-8000-000000000003"),
        generation: 1,
        file_id,
        offset: 3,
    };
    receiver.write_chunk(h, b"def").unwrap();
    receiver.commit().unwrap();
    assert_eq!(
        std::fs::read(dir.path().join("resume.bin")).unwrap(),
        content
    );
}

#[test]
fn receiver_rejects_wrong_offset_and_size() {
    let dir = tempfile::tempdir().unwrap();
    let offer = FileOffer {
        file_id: Uuid::new_v4(),
        name: "x".into(),
        size: 3,
        sha256: sha256_bytes(b"abc"),
    };
    let mut receiver = FileReceiver::new(offer.clone(), dir.path()).unwrap();
    let h = FileChunkHeader {
        version: 1,
        sid: Uuid::new_v4(),
        generation: 1,
        file_id: offer.file_id,
        offset: 2,
    };
    assert!(receiver.write_chunk(h, b"abc").is_err());
}

#[test]
fn backpressure_pauses_and_resumes() {
    let mut b = Backpressure::new();
    assert!(b.can_send());
    assert!(!b.on_queued(BACKPRESSURE_HIGH - 1));
    assert!(b.on_queued(1));
    assert!(!b.can_send());
    assert!(!b.on_flushed(1));
    assert!(b.on_flushed(BACKPRESSURE_HIGH - BACKPRESSURE_LOW));
    assert!(b.can_send());
}

#[test]
fn clipboard_direction_and_echo_suppression() {
    let mut c = ClipboardSync::new(ClipboardDirection::Both);
    let out = c.outbound("hello").unwrap().unwrap();
    assert_eq!(out.text, "hello");
    assert!(c.outbound("hello").unwrap().is_none());
    assert!(c.inbound("hello").unwrap().is_none());
    assert_eq!(c.inbound("world").unwrap().unwrap(), "world");
    c.set_direction(ClipboardDirection::Send);
    assert!(c.inbound("other").unwrap().is_none());
    assert!(c.outbound("other").unwrap().is_some());
}

#[test]
fn clipboard_limit_is_2048_chars() {
    let mut c = ClipboardSync::new(ClipboardDirection::Both);
    assert!(c.outbound(&"x".repeat(2049)).is_err());
}
